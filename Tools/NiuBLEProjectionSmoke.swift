import Foundation
import Security

#if canImport(UIKit)
import UIKit
#endif

// Local smoke harness for App/NiuBLEProjection.swift.
//
// Build with Swift on a machine that has it, for example:
//   swiftc -parse-as-library App/NiuBLEProjection.swift App/NiuBLEImageFrame.swift Tools/NiuBLEProjectionSmoke.swift -o niu-ble-smoke
//
// It uses the real sender and a mock peer. No radio, network, credentials or
// vehicle connection is involved.

private struct MockPeerFailure: Error {}

private final class MockPeer: NiuBLEProjectionTransport {
    var sessionToken: UInt32
    var isConnected = true
    var mtu: Int
    var protocolVersion: Int

    var failSends = false
    var ignoreConfirms = 0
    var ackIndexOverride: UInt16?
    var ackSessionOverride: UInt32?
    var deliverAcknowledgementsSynchronously = false
    var acknowledgementHandler: ((NiuBLEProjectionAcknowledgement) -> Void)?

    private(set) var messages: [NiuBLEProjectionMessage] = []
    private(set) var descriptor: NiuBLEProjectionTransferDescriptor?
    private(set) var metadata: NiuBLEProjectionMetadata?
    private(set) var chunks: [UInt16: Data] = [:]
    private(set) var confirmRequests: [UInt16] = []
    private(set) var protocolViolation: String?
    var acknowledgements: [NiuBLEProjectionAcknowledgement] = []

    init(sessionToken: UInt32 = 0x1234_5678, mtu: Int, protocolVersion: Int) {
        self.sessionToken = sessionToken
        self.mtu = mtu
        self.protocolVersion = protocolVersion
    }

    func send(_ message: NiuBLEProjectionMessage) throws {
        if failSends {
            throw MockPeerFailure()
        }
        messages.append(message)

        switch message {
        case .transferStart(let value):
            descriptor = value
            metadata = value.metadata
            chunks.removeAll()
            confirmRequests.removeAll()
            acknowledgements.removeAll()
            protocolViolation = nil
        case .metadata(let value):
            metadata = value
        case .dataChunk(let index, let payload):
            guard let descriptor = descriptor else {
                protocolViolation = "data chunk before transfer start"
                return
            }
            guard Int(index) < Int(descriptor.chunkCount) else {
                protocolViolation = "chunk index \(index) outside descriptor"
                return
            }
            guard !payload.isEmpty, payload.count <= descriptor.payloadBudget else {
                protocolViolation = "chunk \(index) has invalid length \(payload.count)"
                return
            }
            chunks[index] = payload
        case .confirmRequest(let throughIndex):
            confirmRequests.append(throughIndex)
            guard let descriptor = descriptor, descriptor.chunkCount > 0 else {
                protocolViolation = "confirm before transfer start"
                return
            }
            let lastIndex = descriptor.chunkCount - 1
            guard throughIndex <= lastIndex else {
                protocolViolation = "confirm \(throughIndex) outside descriptor"
                return
            }
            for index in 0...Int(throughIndex) {
                if chunks[UInt16(index)] == nil {
                    protocolViolation = "missing chunk \(index) at confirm \(throughIndex)"
                    return
                }
            }
            if ignoreConfirms > 0 {
                ignoreConfirms -= 1
                return
            }
            var ackIndex = ackIndexOverride ?? throughIndex
            if ackIndex > lastIndex {
                ackIndex = lastIndex
            }
            let session = ackSessionOverride ?? sessionToken
            let acknowledgement = NiuBLEProjectionAcknowledgement(
                sessionToken: session,
                confirmedThroughIndex: ackIndex
            )
            if deliverAcknowledgementsSynchronously, let handler = acknowledgementHandler {
                handler(acknowledgement)
            } else {
                acknowledgements.append(acknowledgement)
            }
        }
    }

    func reassembledData() -> Data? {
        guard let descriptor = descriptor, let metadata = metadata else { return nil }
        var output = Data()
        for index in 0..<Int(descriptor.chunkCount) {
            guard let chunk = chunks[UInt16(index)] else { return nil }
            output.append(chunk)
        }
        guard output.count == Int(metadata.byteLength) else { return nil }
        return output
    }
}

private final class MockNavigationChannel: NiuBLEProjectionNavigationChannel {
    var connectionGeneration: UInt32 = 0x100
    var isReady = true
    var protocolVersion = 21
    var mtu = 100
    var maximumWriteLength = 32
    var autoComplete = true
    var completeWithFailure = false
    var encode: (NiuBLEProjectionMessage) -> Data = { _ in Data([0x01, 0x02]) }

    private(set) var frames: [Data] = []
    private(set) var completions: [(Result<Void, Error>) -> Void] = []

    func encodeNavigationFrame(_ message: NiuBLEProjectionMessage) throws -> Data {
        encode(message)
    }

    func writeNavigationFrame(_ frame: Data,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        frames.append(frame)
        if autoComplete {
            completion(completeWithFailure ? .failure(MockPeerFailure()) : .success(()))
        } else {
            completions.append(completion)
        }
    }

    func finishNext(_ result: Result<Void, Error>) {
        completions.removeFirst()(result)
    }
}

private final class MockMixedChannel: NiuBLEProjectionNavigationChannel,
                                      NiuBLEProjectionSelectiveRetransmitChannel {
    var connectionGeneration: UInt32 = 0x200
    var isReady = true
    var protocolVersion = 20
    var mtu = 512
    var maximumWriteLength = 509
    var supportsWriteWithoutResponse = true
    var maximumWriteLengthWithoutResponse = 509
    var supportsSelectiveRetransmit = false
    var autoComplete = true
    var completeWithFailure = false
    var encode: (NiuBLEProjectionMessage) -> Data = { message in
        switch message {
        case .dataChunk(_, let payload):
            return Data(repeating: 0x5A, count: payload.count + 8)
        default:
            return Data(repeating: 0xA5, count: 8)
        }
    }
    var selectiveEncodeOverride: ((UInt16, Data) throws -> Data)?

    private(set) var writes: [(bytes: Int, mode: NiuBLEProjectionWriteMode)] = []
    private(set) var writtenFrames: [Data] = []
    private(set) var encodedMessages: [NiuBLEProjectionMessage] = []
    private(set) var selectiveChunks: [(index: UInt16, payload: Data)] = []
    private(set) var completions: [(Result<Void, Error>) -> Void] = []

    func encodeNavigationFrame(_ message: NiuBLEProjectionMessage) throws -> Data {
        encodedMessages.append(message)
        return encode(message)
    }

    func encodeSelectiveRetransmitChunk(index: UInt16, payload: Data) throws -> Data {
        selectiveChunks.append((index: index, payload: payload))
        if let selectiveEncodeOverride {
            return try selectiveEncodeOverride(index, payload)
        }
        var frame = Data(capacity: payload.count + 8)
        frame.append(0x05)
        let indexValue = UInt32(index)
        frame.append(UInt8(truncatingIfNeeded: indexValue >> 24))
        frame.append(UInt8(truncatingIfNeeded: indexValue >> 16))
        frame.append(UInt8(truncatingIfNeeded: indexValue >> 8))
        frame.append(UInt8(truncatingIfNeeded: indexValue))
        let size = UInt16(payload.count)
        frame.append(UInt8(truncatingIfNeeded: size >> 8))
        frame.append(UInt8(truncatingIfNeeded: size))
        frame.append(payload)
        var sum = 0
        for byte in frame {
            sum = (sum + Int(byte)) & 0xFF
        }
        frame.append(UInt8(sum))
        return frame
    }

    func writeNavigationFrame(_ frame: Data,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        writeNavigationFrame(frame, mode: .acknowledged, completion: completion)
    }

    func writeNavigationFrame(_ frame: Data,
                              mode: NiuBLEProjectionWriteMode,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        writes.append((bytes: frame.count, mode: mode))
        writtenFrames.append(frame)
        if autoComplete {
            completion(completeWithFailure ? .failure(MockPeerFailure()) : .success(()))
        } else {
            completions.append(completion)
        }
    }

    func finishNext(_ result: Result<Void, Error>) {
        completions.removeFirst()(result)
    }
}

private final class MockNavigationControlModule: NiuBLEAuthorizedNavigationModule,
                                                NiuBLEAuthorizedNavigationModuleCleanup {
    var peerUUID: UUID
    var connectionGeneration: UInt64
    var protocolVersion: Int
    var mtu: Int
    var isReady: Bool
    var targetID: Int
    var synchronizingBaudRate: Bool?
    var hidBacklink: Bool?
    var baudPreparation = NiuPhotoPreparation.unknown
    var navigationPreparation = NiuPhotoPreparation.unknown
    var steps: [String] = []
    var statusCode: Int?
    var probes: [NiuBaudProbe] = []
    var baudReplyTimedOut = false
    var autoRead = true
    func readBaudStatus(_ probe: NiuBaudProbe) -> Bool {
        probes.append(probe)
        if autoRead { probe.complete(connection: connectionGeneration, flags: probes.count == 1 ? 0 : 1 << 30) }
        return true
    }
    func requestBaudSync() { steps.append("baud") }
    func requestNavigationStart() { steps.append("nav") }
    func controlStatus(child: Int, decoded: Data) -> Int? { statusCode }
    private(set) var cleanupCount = 0
    private(set) var protectedPayloads: [Data] = []

    init(context: NiuLiveVehicleConnectionContext,
         mtu: Int = 247,
         targetID: Int = 0x12,
         isReady: Bool = true) {
        self.peerUUID = context.peerIdentifier
        self.connectionGeneration = context.connectionGeneration
        self.protocolVersion = context.protocolVersion
        self.mtu = mtu
        self.isReady = isReady
        self.targetID = targetID
    }

    static func toyProtect(_ payload: Data) -> Data? {
        guard payload.count == 16 else { return nil }
        return Data(payload.map { $0 ^ 0x5A })
    }

    func protectNavigationControlPayload(_ payload: Data) throws -> Data? {
        protectedPayloads.append(payload)
        return Self.toyProtect(payload)
    }

    func unprotectNavigationControlReplyPayload(_ protected: Data) throws -> Data? {
        Self.toyProtect(protected)
    }

    func endAuthorizedNavigationModule() {
        cleanupCount += 1
    }
}

private final class MockGatedNavigationChannel: NiuBLEProjectionNavigationChannel {
    var connectionGeneration: UInt32 = 7
    var isReady = true
    var protocolVersion = 20
    var mtu = 247
    var maximumWriteLength = 509
    var supportsWriteWithoutResponse = false
    var maximumWriteLengthWithoutResponse = 0
    var navigationControlGate: NiuBLEProjectionNavigationControlGate?
    weak var provider: NiuBLEAuthorizedNavigationModuleProvider?
    var autoComplete = true

    private(set) var writtenFrames: [Data] = []
    private(set) var encodedMessages: [NiuBLEProjectionMessage] = []
    private(set) var completions: [(Result<Void, Error>) -> Void] = []

    func encodeNavigationFrame(_ message: NiuBLEProjectionMessage) throws -> Data {
        encodedMessages.append(message)
        guard let provider else { throw MockPeerFailure() }
        return try provider.encodeNavigationMessage(message)
    }

    func writeNavigationFrame(_ frame: Data,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        writtenFrames.append(frame)
        if autoComplete {
            completion(.success(()))
        } else {
            completions.append(completion)
        }
    }

    func finishNext(_ result: Result<Void, Error>) {
        completions.removeFirst()(result)
    }
}

private final class MockAuthorizationProvider: NiuVehicleAuthorizationProvider {
    var isLiveAuthorizedAdapter: Bool
    var authorizedConnectionGeneration: UInt64?
    var readyToAuthenticateGeneration: UInt64?
    var callbackTime: TimeInterval = 0
    var cancelReply: NiuVehicleAuthorizationReply?

    private(set) var requests: [NiuVehicleAuthorizationRequest] = []
    private(set) var cancellations: [NiuVehicleAuthorizationIdentity] = []
    private var responders: [NiuVehicleAuthorizationIdentity:
                                (NiuVehicleAuthorizationResponse) -> Void] = [:]
    private var lastResponder: ((NiuVehicleAuthorizationResponse) -> Void)?

    init(isLiveAuthorizedAdapter: Bool = true,
         authorizedConnectionGeneration: UInt64? = 1,
         readyToAuthenticateGeneration: UInt64? = nil) {
        self.isLiveAuthorizedAdapter = isLiveAuthorizedAdapter
        self.authorizedConnectionGeneration = authorizedConnectionGeneration
        self.readyToAuthenticateGeneration = readyToAuthenticateGeneration
    }

    var lastRequest: NiuVehicleAuthorizationRequest? { requests.last }

    func beginAuthorization(_ request: NiuVehicleAuthorizationRequest,
                            respond: @escaping (NiuVehicleAuthorizationResponse) -> Void) {
        requests.append(request)
        responders[request.identity] = respond
        lastResponder = respond
    }

    func cancelAuthorization(_ identity: NiuVehicleAuthorizationIdentity) {
        cancellations.append(identity)
        if let cancelReply, let respond = responders[identity] {
            respond(NiuVehicleAuthorizationResponse(identity: identity, reply: cancelReply))
        }
    }

    func respond(to identity: NiuVehicleAuthorizationIdentity,
                 reply: NiuVehicleAuthorizationReply) {
        responders[identity]?(NiuVehicleAuthorizationResponse(identity: identity, reply: reply))
    }

    func respondRaw(_ response: NiuVehicleAuthorizationResponse) {
        lastResponder?(response)
    }

    func respondToLast(_ reply: NiuVehicleAuthorizationReply) {
        guard let request = requests.last else { return }
        respond(to: request.identity, reply: reply)
    }

    /// Models a real adapter: it records the authorized generation before it
    /// reports a grant.
    func grant(establishingGeneration generation: UInt64) {
        authorizedConnectionGeneration = generation
        respondToLast(.granted)
    }
}

private final class MockLiveAdapterSession: NiuLiveVehicleAdapterSession,
                                           NiuLiveVehicleAdapterSessionCleanup,
                                           NiuLiveVehicleAdapterAuthorizedCapabilities {
    var authorizationProvider: NiuVehicleAuthorizationProvider
    var capabilities: NiuLiveAdapterCapabilitySet
    var boundContext = NiuLiveVehicleConnectionContext(
        peerIdentifier: UUID(),
        connectionGeneration: 0,
        protocolVersion: 0)
    var projectionStatusSource: AnyObject?
    var bluetoothNavigationSource: AnyObject?
    /// Post-authorization contribution used by the delayed-binding regression.
    var authorizedCapabilityContribution: NiuLiveVehicleAuthorizedCapabilities?
    private(set) var authorizedCapabilityCallCount = 0
    private(set) var cleanupCount = 0

    init(authorizationProvider: NiuVehicleAuthorizationProvider,
         capabilities: NiuLiveAdapterCapabilitySet,
         projectionStatusSource: AnyObject? = nil,
         bluetoothNavigationSource: AnyObject? = nil) {
        self.authorizationProvider = authorizationProvider
        self.capabilities = capabilities
        self.projectionStatusSource = projectionStatusSource
        self.bluetoothNavigationSource = bluetoothNavigationSource
    }

    func authorizedCapabilities() -> NiuLiveVehicleAuthorizedCapabilities? {
        authorizedCapabilityCallCount += 1
        return authorizedCapabilityContribution
    }

    func endLiveSession() {
        cleanupCount += 1
    }
}

private final class MockCapabilityMarker {}

private final class MockLiveAdapterFactory: NiuLiveVehicleAdapterFactory {
    var session: MockLiveAdapterSession?
    /// When false the factory returns a session still bound to another context.
    var rebindToContext = true
    private(set) var contexts: [NiuLiveVehicleConnectionContext] = []

    func makeLiveSession(for context: NiuLiveVehicleConnectionContext)
        -> NiuLiveVehicleAdapterSession? {
        contexts.append(context)
        if rebindToContext {
            session?.boundContext = context
        }
        return session
    }
}

private final class CloudAuthTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var lists: [String: [String]] = [:]

    func bump(_ key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let value = (counts[key] ?? 0) + 1
        counts[key] = value
        return value
    }

    func count(_ key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[key] ?? 0
    }

    func append(_ key: String, _ value: String) {
        lock.lock(); defer { lock.unlock() }
        lists[key, default: []].append(value)
    }

    func list(_ key: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return lists[key] ?? []
    }
}

private func cloudTestOAuth(_ token: String, _ refresh: String?,
                            _ expires: Any? = nil) -> NiuKqiCloudJSON {
    var info: [String: Any] = ["access_token": token]
    if let refresh { info["refresh_token"] = refresh }
    if let expires { info["expires_in"] = expires }
    return NiuKqiCloudJSON(value: ["token": info])
}

private func cloudTestHooks(_ state: CloudAuthTestState) -> NiuKqiCloudAuthHooks {
    NiuKqiCloudAuthHooks(
        sessionDidRenew: { session in state.append("renewed", session.token) },
        passwordRejected: { session in state.append("rejected", session.token) },
        manualLoginRequired: { session in state.append("manual", session.token) }
    )
}

@main
struct NiuBLEProjectionSmoke {
    static func cloudAuthChecks() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let digest = NiuKqiCloud.passwordHash("synthetic-password")
        precondition(digest == "6ee7966bfda254813a6a475e009f6780")
        precondition(NiuKqiCloudSession.normalizedPasswordFallback(
            account: " owner@example.test ", hash: "NOT-HEX").0 == nil)

        let legacyJSON: [String: Any] = [
            "token": "legacy-token", "appId": "test-app", "sn": "TEST0001",
            "mac": "aabbccddeeff", "overseas": false,
            "expiry": fixedNow.timeIntervalSinceReferenceDate + 3600
        ]
        let legacyData = try! JSONSerialization.data(withJSONObject: legacyJSON)
        let legacy = NiuKqiCloudKeepLogin.decodeRecord(
            legacyData, mac: "aabbccddeeff", now: fixedNow, autoReloginEnabled: true)
        precondition(legacy?.sn == "TEST0001" && legacy?.session.token == "legacy-token")
        precondition(legacy?.session.refreshToken == nil)
        precondition(NiuKqiCloudKeepLogin.decodeRecord(
            legacyData, mac: "aabbccddeeff", now: fixedNow.addingTimeInterval(7200),
            autoReloginEnabled: true) == nil)
        var renewableJSON = legacyJSON
        renewableJSON["expiry"] = fixedNow.timeIntervalSinceReferenceDate - 10
        renewableJSON["refreshToken"] = "refresh-token"
        renewableJSON["fallbackAccount"] = "owner@example.test"
        renewableJSON["fallbackPasswordHash"] = digest
        let renewableData = try! JSONSerialization.data(withJSONObject: renewableJSON)
        let ignoredFallback = NiuKqiCloudKeepLogin.decodeRecord(
            renewableData, mac: "aabbccddeeff", now: fixedNow, autoReloginEnabled: false)
        precondition(ignoredFallback?.session.refreshToken == "refresh-token")
        precondition(ignoredFallback?.session.hasPasswordFallback == false)
        let renewedFallback = NiuKqiCloudKeepLogin.decodeRecord(
            renewableData, mac: "aabbccddeeff", now: fixedNow, autoReloginEnabled: true)
        precondition(renewedFallback?.session.hasPasswordFallback == true)
        precondition(renewedFallback?.session.passwordFallbackHash == digest)
        let masked = renewedFallback!.session.description
        precondition(!masked.contains("refresh-token") && !masked.contains(digest) &&
                     !masked.contains("owner@example.test"))

        let zeroExpiry = NiuKqiCloud.parseLoginSession(
            data: ["token": ["access_token": "access", "refresh_token": "refresh",
                             "expires_in": 0]],
            region: .domestic, appId: "test-app", now: fixedNow)
        precondition(zeroExpiry?.token == "access" && zeroExpiry?.refreshToken == "refresh" &&
                     zeroExpiry?.expiresAt == nil)
        precondition(zeroExpiry?.isUsable(now: fixedNow.addingTimeInterval(10 * 365 * 86400)) == true)
        let fallbackSession = NiuKqiCloud.parseLoginSession(
            data: ["token": ["access_token": "access"]],
            region: .overseas, appId: "test-app", now: fixedNow,
            fallbackAccount: "owner@example.test", fallbackPasswordHash: digest)
        precondition(fallbackSession?.hasPasswordFallback == true)
        let expiredRenewable = NiuKqiCloudSession(
            token: "expired", region: .domestic, appId: "test-app",
            expiresAt: fixedNow.addingTimeInterval(-1), refreshToken: "refresh",
            passwordFallbackAccount: "owner@example.test", passwordFallbackHash: digest)
        let usable = NiuKqiCloudMemorySnapshot(session: expiredRenewable,
                                               sn: "TEST0001", generation: 1)
        precondition(usable.isUsable(now: fixedNow))
        let expiredPlain = NiuKqiCloudSession(
            token: "expired", region: .domestic, appId: "test-app",
            expiresAt: fixedNow.addingTimeInterval(-1))
        precondition(!NiuKqiCloudMemorySnapshot(session: expiredPlain,
                                                sn: "TEST0001", generation: 1).isUsable(now: fixedNow))
        let uniqueA = NiuKqiCloudSession(token: "a", region: .domestic, appId: "app")
        let uniqueB = NiuKqiCloudSession(token: "a", region: .domestic, appId: "app")
        precondition(uniqueA != uniqueB)

        do {
            let state = CloudAuthTestState()
            let transport: NiuKqiCloudExecutor = { spec in
                if spec.form?["grant_type"] == "refresh_token" {
                    _ = state.bump("refresh")
                    precondition(spec.method == "POST" &&
                                 spec.url == "https://account.niu.com/v3/api/oauth2/token")
                    precondition(spec.form?["scope"] == "base" &&
                                 spec.form?["refresh_token"] == "old-refresh" &&
                                 spec.form?["app_id"] == "test-app" && spec.token == nil)
                    return cloudTestOAuth("new-access", "rotated-refresh", 3600)
                }
                _ = state.bump("get")
                if spec.token == "new-access" {
                    return NiuKqiCloudJSON(value: ["ok": true])
                }
                throw NiuKqiError.response("unauthorized", httpStatus: 401, cloudStatus: 1131)
            }
            let session = NiuKqiCloudSession(
                token: "old-access", region: .domestic, appId: "test-app",
                expiresAt: fixedNow.addingTimeInterval(3600), refreshToken: "old-refresh")
            let result = try await NiuKqiCloud.authenticatedGET(
                session, url: "https://app-api.niu.com/v5/scooter/list",
                transport: transport, now: { fixedNow }, leeway: 60, hooks: cloudTestHooks(state))
            precondition(result["ok"] as? Bool == true)
            precondition(state.count("refresh") == 1 && state.count("get") == 2)
            precondition(session.token == "new-access" &&
                         session.refreshToken == "rotated-refresh")
            precondition(state.list("renewed") == ["new-access"])
            precondition(state.list("rejected").isEmpty && state.list("manual").isEmpty)
        }

        do {
            let state = CloudAuthTestState()
            let transport: NiuKqiCloudExecutor = { spec in
                switch spec.form?["grant_type"] {
                case "refresh_token":
                    _ = state.bump("refresh")
                    throw NiuKqiError.response("revoked", httpStatus: 401, cloudStatus: 1131)
                case "password":
                    _ = state.bump("password")
                    precondition(spec.form?["account"] == "owner@example.test" &&
                                 spec.form?["password"] == digest &&
                                 spec.form?["scope"] == "base" &&
                                 spec.form?["app_id"] == "test-app")
                    return cloudTestOAuth("password-access", "password-refresh", 3600)
                default:
                    _ = state.bump("get")
                    if spec.token == "password-access" {
                        return NiuKqiCloudJSON(value: ["ok": true])
                    }
                    throw NiuKqiError.response("unauthorized", httpStatus: 401, cloudStatus: nil)
                }
            }
            let session = NiuKqiCloudSession(
                token: "old-access", region: .overseas, appId: "test-app",
                expiresAt: fixedNow.addingTimeInterval(3600), refreshToken: "bad-refresh",
                passwordFallbackAccount: "owner@example.test", passwordFallbackHash: digest)
            let result = try await NiuKqiCloud.authenticatedGET(
                session, url: "https://app-api-fk.niu.com/v5/scooter/list",
                transport: transport, now: { fixedNow }, leeway: 60, hooks: cloudTestHooks(state))
            precondition(result["ok"] as? Bool == true)
            precondition(state.count("refresh") == 1 && state.count("password") == 1 &&
                         state.count("get") == 2)
            precondition(session.token == "password-access" &&
                         session.refreshToken == "password-refresh" &&
                         session.hasPasswordFallback)
            precondition(state.list("renewed") == ["password-access"])
        }

        do {
            let state = CloudAuthTestState()
            let transport: NiuKqiCloudExecutor = { spec in
                switch spec.form?["grant_type"] {
                case "refresh_token":
                    _ = state.bump("refresh")
                    throw NiuKqiError.response("revoked", httpStatus: 401, cloudStatus: 1131)
                case "password":
                    _ = state.bump("password")
                    throw NiuKqiError.response("bad", httpStatus: 200, cloudStatus: 20014)
                default:
                    _ = state.bump("get")
                    throw NiuKqiError.response("unauthorized", httpStatus: 401, cloudStatus: 1131)
                }
            }
            let session = NiuKqiCloudSession(
                token: "old", region: .domestic, appId: "test-app",
                expiresAt: fixedNow.addingTimeInterval(3600), refreshToken: "bad",
                passwordFallbackAccount: "owner@example.test", passwordFallbackHash: digest)
            do {
                _ = try await NiuKqiCloud.authenticatedGET(
                    session, url: "https://app-api.niu.com/v5/scooter/list",
                    transport: transport, now: { fixedNow }, leeway: 60, hooks: cloudTestHooks(state))
                preconditionFailure("password rejection must fail")
            } catch let error as NiuKqiError {
                if case .authRequired(let message) = error {
                    precondition(!message.contains(digest))
                } else {
                    preconditionFailure("expected authRequired")
                }
            } catch {
                throw error
            }
            precondition(state.count("refresh") == 1 && state.count("password") == 1)
            precondition(state.list("rejected") == ["old"])
            precondition(!session.hasRenewalMaterial)
            do {
                _ = try await NiuKqiCloud.authenticatedGET(
                    session, url: "https://app-api.niu.com/v5/scooter/list",
                    transport: transport, now: { fixedNow }, leeway: 60, hooks: cloudTestHooks(state))
                preconditionFailure("manual login must remain required")
            } catch let error as NiuKqiError {
                if case .authRequired = error {} else { preconditionFailure("expected authRequired") }
            } catch {
                throw error
            }
            precondition(state.count("refresh") == 1 && state.count("password") == 1)
        }

        do {
            let state = CloudAuthTestState()
            let transport: NiuKqiCloudExecutor = { spec in
                switch spec.form?["grant_type"] {
                case "refresh_token":
                    _ = state.bump("refresh")
                    throw URLError(.notConnectedToInternet)
                case "password":
                    _ = state.bump("password")
                    return cloudTestOAuth("unexpected", nil)
                default:
                    _ = state.bump("get")
                    throw NiuKqiError.response("unauthorized", httpStatus: 401, cloudStatus: 1131)
                }
            }
            let session = NiuKqiCloudSession(
                token: "old", region: .domestic, appId: "test-app",
                expiresAt: fixedNow.addingTimeInterval(3600), refreshToken: "refresh",
                passwordFallbackAccount: "owner@example.test", passwordFallbackHash: digest)
            do {
                _ = try await NiuKqiCloud.authenticatedGET(
                    session, url: "https://app-api.niu.com/v5/scooter/list",
                    transport: transport, now: { fixedNow }, leeway: 60, hooks: cloudTestHooks(state))
                preconditionFailure("transient failure must fail")
            } catch let error as NiuKqiError {
                precondition(!NiuKqiCloud.isDefinitiveAuthFailure(error))
            } catch {
                throw error
            }
            precondition(state.count("password") == 0 && state.count("get") == 1)
            precondition(session.token == "old" && session.refreshToken == "refresh" &&
                         session.hasPasswordFallback)
            precondition(state.list("manual").isEmpty && state.list("rejected").isEmpty)
        }

        do {
            let state = CloudAuthTestState()
            let transport: NiuKqiCloudExecutor = { spec in
                if spec.form?["grant_type"] == "refresh_token" {
                    _ = state.bump("refresh")
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    return cloudTestOAuth("new-access", "new-refresh", 3600)
                }
                _ = state.bump("get")
                if spec.token == "new-access" {
                    return NiuKqiCloudJSON(value: ["ok": true])
                }
                throw NiuKqiError.response("unauthorized", httpStatus: 401, cloudStatus: nil)
            }
            let session = NiuKqiCloudSession(
                token: "old-access", region: .domestic, appId: "test-app",
                expiresAt: fixedNow.addingTimeInterval(10), refreshToken: "old-refresh")
            let successes = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        let value = try? await NiuKqiCloud.authenticatedGET(
                            session, url: "https://app-api.niu.com/v5/scooter/list",
                            transport: transport, now: { fixedNow }, leeway: 60,
                            hooks: cloudTestHooks(state))
                        return (value?["ok"] as? Bool) ?? false
                    }
                }
                var count = 0
                for await success in group {
                    if success { count += 1 }
                }
                return count
            }
            precondition(successes == 2 && state.count("refresh") == 1)
        }

        do {
            let session = NiuKqiCloudSession(
                token: "current", region: .domestic, appId: "test-app",
                expiresAt: fixedNow.addingTimeInterval(3600), refreshToken: "refresh")
            let applied = session.applyRenewal(
                expectedToken: "stale", token: "stale-response",
                refreshToken: "stale-refresh", replaceRefreshToken: false,
                expiresAt: fixedNow)
            precondition(!applied && session.token == "current" &&
                         session.refreshToken == "refresh")
            let stableID = session.sessionID
            precondition(session.applyRenewal(
                expectedToken: "current", token: "next",
                refreshToken: "rotated", replaceRefreshToken: true,
                expiresAt: fixedNow.addingTimeInterval(3600)))
            precondition(session.sessionID == stableID && session.token == "next")
            let rebound = session.withNewSessionID()
            precondition(rebound.sessionID != stableID && rebound.token == "next")
        }
    }

    static func photoPolicyChecks() {
        let peer = UUID()
        var keys = Set<String>()
        for version in [10, 20, 21] {
            let binding = NiuLiveVehicleConnectionContext(peerIdentifier: peer, connectionGeneration: 1,
                                                          protocolVersion: version)
            let ticket = NiuKqiCredentials(bleMac: "00:11:22:33:44:55", blePassword: "test",
                bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: version)
            let current = NiuSavedVehicle(credential: ticket, peer: peer)
            precondition(NiuPhotoCapability.refusal(vehicle: current, authorized: ticket, binding: binding) == nil)
            for live in [10, 20, 21] {
                let link = NiuLiveVehicleConnectionContext(peerIdentifier: peer, connectionGeneration: 1,
                                                           protocolVersion: live)
                for support in [true, false, nil] as [Bool?] {
                    for hasKey in [true, false] {
                        var candidate = ticket
                        candidate.projectionFeatures = support.map { ["bluetooth_pic_navigation": $0] }
                        let saved = NiuSavedVehicle(credential: candidate, peer: peer)
                        let reason = NiuPhotoCapability.refusal(vehicle: saved, authorized: candidate,
                                                               binding: link, hasV20SessionKey: hasKey)
                        let allowed: Bool
                        if version == live {
                            allowed = support != false
                        } else if support == true {
                            allowed = (version == 20 && live == 21)
                                || (version == 21 && live == 20 && hasKey)
                        } else {
                            allowed = false
                        }
                        precondition((reason == nil) == allowed)
                        if version == 21 && live == 20 && support == true && !hasKey {
                            precondition(reason == NiuPhotoCapability.missingSessionKey)
                        }
                        if support == nil && version != live {
                            precondition(reason == NiuPhotoCapability.unconfirmed)
                        }
                        if support == false {
                            precondition(reason == NiuPhotoCapability.unsupported)
                        }
                        let message = NiuPhotoCapability.diagnostic(ticket: candidate, binding: link, refusal: reason)
                        precondition(message.contains("票据 v\(version) · GATT v\(live)"))
                        precondition(!message.contains(peer.uuidString) && !message.contains(candidate.bleMac))
                    }
                }
            }
            var denied = ticket
            denied.projectionFeatures = ["wifi_navigation": true, "bluetooth_navigation": true,
                                         "bluetooth_pic_navigation": false]
            let noImage = NiuSavedVehicle(credential: denied, peer: peer)
            precondition(NiuPhotoCapability.refusal(vehicle: noImage, authorized: ticket, binding: binding)
                == NiuPhotoCapability.unsupported)
            precondition(NiuPhotoCapability.refusal(vehicle: noImage, authorized: denied, binding: binding)
                == NiuPhotoCapability.unsupported)
            for wrongPeer in [nil, UUID()] as [UUID?] {
                let wrong = NiuSavedVehicle(credential: ticket, peer: wrongPeer)
                precondition(NiuPhotoCapability.refusal(vehicle: wrong, authorized: ticket, binding: binding)
                    == NiuPhotoCapability.changed)
            }
            let key = NiuPhotoCapability.receiptKey(vehicle: ticket.normalizedMac, binding: binding)
            precondition(!key.contains(peer.uuidString) && !key.contains(ticket.normalizedMac))
            precondition(keys.insert(key).inserted)
            precondition(key != NiuPhotoCapability.receiptKey(vehicle: "other", binding: binding))
        }
        precondition(NiuPhotoCapability.recent(10, now: 11))
        precondition(!NiuPhotoCapability.recent(10, now: 10 + 30 * 86400))
        precondition(!NiuPhotoCapability.recent(10, now: 9))
        precondition(NiuPhotoCapability.failure(.busy) == NiuPhotoCapability.busy)
        precondition(NiuPhotoCapability.failure(.acknowledgementTimeout(attempts: 2)).contains("超时"))
        let ticket20 = NiuKqiCredentials(bleMac: "00:11:22:33:44:55", blePassword: "test",
            bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: 20)
        let binding21 = NiuLiveVehicleConnectionContext(peerIdentifier: peer, connectionGeneration: 1,
                                                        protocolVersion: 21)
        var granted = ticket20
        granted.projectionFeatures = ["bluetooth_pic_navigation": true]
        let saved = NiuSavedVehicle(credential: granted, peer: peer)
        precondition(NiuPhotoCapability.refusal(vehicle: saved, authorized: granted, binding: binding21) == nil)
        precondition(NiuPhotoCapability.refusal(vehicle: saved, authorized: ticket20, binding: binding21)
            == NiuPhotoCapability.replaced)
        let stale = NiuLiveVehicleConnectionContext(peerIdentifier: peer, connectionGeneration: 0,
                                                    protocolVersion: 21)
        precondition(NiuPhotoCapability.refusal(vehicle: saved, authorized: granted, binding: stale)
            == NiuPhotoCapability.changed)
        precondition(NiuPhotoCapability.refusal(vehicle: NiuSavedVehicle(credential: granted, peer: UUID()),
            authorized: granted, binding: binding21) == NiuPhotoCapability.changed)
        precondition(NiuPhotoCapability.refusal(vehicle: saved, authorized: granted,
            binding: NiuLiveVehicleConnectionContext(peerIdentifier: peer, connectionGeneration: 1,
                protocolVersion: 10)) == NiuPhotoCapability.protocolMismatch)
        precondition(NiuWindPhotoChannel.isValidSessionKey("0123456789abcdef0123456789abcdef"))
        precondition(NiuWindPhotoChannel.isValidSessionKey("0123456789abcdef"))
        precondition(!NiuWindPhotoChannel.isValidSessionKey(nil) && !NiuWindPhotoChannel.isValidSessionKey(""))
        precondition(!NiuWindPhotoChannel.isValidSessionKey("too-short"))
    }

    static func photoContinuityChecks() {
        let peer = UUID()
        let otherPeer = UUID()
        let liveID = UUID()
        let otherLiveID = UUID()

        func ticket(_ version: Int) -> NiuKqiCredentials {
            var value = NiuKqiCredentials(bleMac: "00:11:22:33:44:55", blePassword: "test",
                bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: version)
            value.projectionFeatures = ["bluetooth_pic_navigation": true]
            return value
        }

        for version in [10, 20, 21] {
            let authorized = ticket(version)
            let saved = NiuSavedVehicle(credential: authorized, peer: peer)
            let binding = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                connectionGeneration: 9, protocolVersion: version)
            let otherPeerBinding = NiuLiveVehicleConnectionContext(peerIdentifier: otherPeer,
                connectionGeneration: 9, protocolVersion: version)
            let nextGenerationBinding = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                connectionGeneration: 10, protocolVersion: version)
            let otherProtocol = version == 21 ? 20 : 21
            let otherProtocolBinding = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                connectionGeneration: 9, protocolVersion: otherProtocol)
            var revision: UInt64 = 3
            var reads = 0
            var snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                status: errSecSuccess, revision: revision)
            var gate = NiuPhotoLiveContinuityGate()

            func evaluate(_ id: UUID?, _ singleFrame: Bool, _ protected: Bool,
                          _ link: NiuLiveVehicleConnectionContext,
                          _ credential: NiuKqiCredentials) -> String? {
                gate.refusal(livePhotoID: id,
                             singleFrame: singleFrame,
                             binding: link,
                             protectedDataAvailable: protected,
                             authorized: credential,
                             hasV20SessionKey: true,
                             currentRevision: { revision },
                             loadSnapshot: {
                                 reads += 1
                                 return snapshot
                             })
            }

            func reestablishLocked() {
                revision = 3
                snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                    status: errSecSuccess, revision: revision)
                precondition(evaluate(liveID, false, true, binding, authorized) == nil)
                precondition(evaluate(liveID, false, false, binding, authorized) == nil)
            }

            // Initial locked state has no stamp and must deny without a vault read.
            precondition(evaluate(liveID, false, false, binding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == 0 && gate.stamp == nil)

            // First unlocked send validates fully once for this exact stream.
            precondition(evaluate(liveID, false, true, binding, authorized) == nil)
            precondition(reads == 1)
            precondition(gate.stamp?.livePhotoID == liveID)
            precondition(gate.stamp?.vaultRevision == revision)
            precondition(gate.stamp?.protocolVersion == version)

            // The version-mismatch guard reuses the same proof without any vault read.
            let proofReads = reads
            let proofRevision = revision
            precondition(gate.hasReusableStamp(livePhotoID: liveID, binding: binding,
                protectedDataAvailable: true, currentRevision: { proofRevision }))
            precondition(!gate.hasReusableStamp(livePhotoID: otherLiveID, binding: binding,
                protectedDataAvailable: true, currentRevision: { proofRevision }))
            precondition(!gate.hasReusableStamp(livePhotoID: liveID, binding: binding,
                protectedDataAvailable: true, currentRevision: { proofRevision + 1 }))
            precondition(reads == proofReads)

            // Many unlocked frames reuse the verified stamp with no vault reads.
            for _ in 0..<500 {
                precondition(evaluate(liveID, false, true, binding, authorized) == nil)
            }
            precondition(reads == 1)

            // Many locked frames keep the same live stream with no vault reads.
            for _ in 0..<500 {
                precondition(evaluate(liveID, false, false, binding, authorized) == nil)
            }
            precondition(reads == 1)

            // Locked mismatches deny without a vault read and clear the stamp.
            precondition(evaluate(otherLiveID, false, false, binding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == 1 && gate.stamp == nil)

            reestablishLocked()
            let readsBeforePeer = reads
            precondition(evaluate(liveID, false, false, otherPeerBinding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == readsBeforePeer && gate.stamp == nil)

            reestablishLocked()
            let readsBeforeGeneration = reads
            precondition(evaluate(liveID, false, false, nextGenerationBinding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == readsBeforeGeneration && gate.stamp == nil)

            reestablishLocked()
            let readsBeforeProtocol = reads
            precondition(evaluate(liveID, false, false, otherProtocolBinding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == readsBeforeProtocol && gate.stamp == nil)

            reestablishLocked()
            let readsBeforeRevision = reads
            revision += 1
            precondition(evaluate(liveID, false, false, binding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == readsBeforeRevision && gate.stamp == nil)
            revision = 3

            // Unlock revalidates even with an otherwise matching stamp, and a
            // freshly readable rejection clears continuity.
            reestablishLocked()
            let readsBeforeUnlock = reads
            snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                status: errSecSuccess, revision: revision)
            precondition(evaluate(liveID, false, true, binding, authorized) == nil)
            precondition(reads == readsBeforeUnlock + 1)
            precondition(evaluate(liveID, false, true, binding, authorized) == nil)
            precondition(reads == readsBeforeUnlock + 1)
            var revoked = authorized
            revoked.projectionFeatures = ["bluetooth_pic_navigation": false]
            let revokedSaved = NiuSavedVehicle(credential: revoked, peer: peer)
            let readsBeforeLockedFailure = reads
            precondition(evaluate(liveID, false, false, binding, authorized) == nil)
            precondition(reads == readsBeforeLockedFailure)
            snapshot = NiuKqiCredentialSnapshot(vehicle: revokedSaved,
                status: errSecSuccess, revision: revision)
            precondition(evaluate(liveID, false, true, binding, authorized) == NiuPhotoCapability.unsupported)
            precondition(reads == readsBeforeLockedFailure + 1 && gate.stamp == nil)

            // Readable revision changes revalidate; only unchanged revision reuses.
            gate.invalidate()
            snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                status: errSecSuccess, revision: 3)
            revision = 3
            precondition(evaluate(liveID, false, true, binding, authorized) == nil)
            let readsBeforeRevisionRevalidate = reads
            revision = 4
            snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                status: errSecSuccess, revision: 4)
            precondition(evaluate(liveID, false, true, binding, authorized) == nil)
            precondition(reads == readsBeforeRevisionRevalidate + 1)
            precondition(gate.stamp?.vaultRevision == 4)
            revision = 3

            // Missing, decode failure, lock-status and other read errors never grant.
            for status in [errSecItemNotFound, errSecDecode, errSecInteractionNotAllowed] {
                gate.invalidate()
                snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                    status: status, revision: revision)
                let before = reads
                precondition(evaluate(liveID, false, true, binding, authorized) == NiuPhotoCapability.changed)
                precondition(reads == before + 1 && gate.stamp == nil)
            }
            gate.invalidate()
            snapshot = NiuKqiCredentialSnapshot(vehicle: nil,
                status: errSecSuccess, revision: revision)
            let readsBeforeNilVehicle = reads
            precondition(evaluate(liveID, false, true, binding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == readsBeforeNilVehicle + 1 && gate.stamp == nil)

            // Failed initial validation leaves no stamp; every attempt re-reads.
            gate.invalidate()
            snapshot = NiuKqiCredentialSnapshot(vehicle: revokedSaved,
                status: errSecSuccess, revision: revision)
            let readsBeforeInitialFailure = reads
            precondition(evaluate(liveID, false, true, binding, authorized) == NiuPhotoCapability.unsupported)
            precondition(evaluate(liveID, false, true, binding, authorized) == NiuPhotoCapability.unsupported)
            precondition(reads == readsBeforeInitialFailure + 2 && gate.stamp == nil)

            // Single-image sends always validate and never keep a stamp; locked
            // single-image sends deny and drop any existing continuous stamp.
            snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                status: errSecSuccess, revision: revision)
            gate.invalidate()
            let readsBeforeSingle = reads
            for _ in 0..<25 {
                precondition(evaluate(liveID, true, true, binding, authorized) == nil)
            }
            precondition(reads == readsBeforeSingle + 25 && gate.stamp == nil)
            precondition(evaluate(liveID, false, true, binding, authorized) == nil)
            let readsBeforeLockedSingle = reads
            precondition(evaluate(liveID, true, false, binding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == readsBeforeLockedSingle && gate.stamp == nil)

            // Stop/invalidation requires fresh validation; locked state cannot regrant.
            gate.invalidate()
            let readsBeforeStopLocked = reads
            precondition(evaluate(liveID, false, false, binding, authorized) == NiuPhotoCapability.changed)
            precondition(reads == readsBeforeStopLocked && gate.stamp == nil)
            precondition(evaluate(liveID, false, true, binding, authorized) == nil)
            precondition(reads == readsBeforeStopLocked + 1)

            // A new provider instance starts without any inherited stamp.
            var freshGate = NiuPhotoLiveContinuityGate()
            var freshReads = 0
            let freshSnapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                status: errSecSuccess, revision: 3)
            precondition(freshGate.refusal(livePhotoID: liveID, singleFrame: false, binding: binding,
                protectedDataAvailable: false, authorized: authorized, hasV20SessionKey: true,
                currentRevision: { 3 }, loadSnapshot: {
                    freshReads += 1
                    return freshSnapshot
                }) == NiuPhotoCapability.changed)
            precondition(freshReads == 0)
            precondition(freshGate.refusal(livePhotoID: liveID, singleFrame: false, binding: binding,
                protectedDataAvailable: true, authorized: authorized, hasV20SessionKey: true,
                currentRevision: { 3 }, loadSnapshot: {
                    freshReads += 1
                    return freshSnapshot
                }) == nil)
            precondition(freshReads == 1)
        }
    }

    static func hotspotGrantChecks() {
        let adapterID = UUID()
        let otherAdapterID = UUID()
        let peer = UUID()
        let otherPeer = UUID()

        func credentials(_ version: Int) -> NiuKqiCredentials {
            var value = NiuKqiCredentials(bleMac: "00:11:22:33:44:55", blePassword: "test",
                bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: version)
            value.projectionFeatures = ["wifi_navigation": true]
            return value
        }

        for version in [20, 21] {
            let authorized = credentials(version)
            let saved = NiuSavedVehicle(credential: authorized, peer: peer)
            let unbound = NiuSavedVehicle(credential: authorized, peer: nil)
            let wrongPeer = NiuSavedVehicle(credential: authorized, peer: otherPeer)
            var changedCredential = authorized
            changedCredential.vehicleLabel = "other"
            let changedRecord = NiuSavedVehicle(credential: changedCredential, peer: peer)
            let binding = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                connectionGeneration: 7, protocolVersion: version)
            let otherPeerBinding = NiuLiveVehicleConnectionContext(peerIdentifier: otherPeer,
                connectionGeneration: 7, protocolVersion: version)
            let nextGenerationBinding = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                connectionGeneration: 8, protocolVersion: version)
            let otherProtocol = version == 21 ? 20 : 21
            let otherProtocolBinding = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                connectionGeneration: 7, protocolVersion: otherProtocol)

            for route in [NiuHotspotGrantRoute.compatibleWiFi, .phoneHotspot] {
                var revision: UInt64 = 5
                var reads = 0
                var snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                    status: errSecSuccess, revision: revision)
                var gate = NiuHotspotGrantGate()

                func evaluate(_ adapter: UUID, _ link: NiuLiveVehicleConnectionContext,
                              _ route: NiuHotspotGrantRoute?, _ protected: Bool,
                              _ credential: NiuKqiCredentials, _ hasKey: Bool,
                              _ authorizedGeneration: UInt64?, _ fresh: Bool) -> Bool {
                    gate.authorized(adapterID: adapter,
                                    binding: link,
                                    route: route,
                                    protectedDataAvailable: protected,
                                    authorized: credential,
                                    hasSessionKey: hasKey,
                                    authorizedGeneration: authorizedGeneration,
                                    freshValidation: fresh,
                                    currentRevision: { revision },
                                    loadSnapshot: {
                                        reads += 1
                                        return snapshot
                                    })
                }

                func reestablishLocked(_ route: NiuHotspotGrantRoute) {
                    revision = 5
                    snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                        status: errSecSuccess, revision: revision)
                    precondition(evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                    precondition(evaluate(adapterID, binding, route, false, authorized, true, 7, false))
                }

                // Initial locked state denies without reading secure storage.
                precondition(!evaluate(adapterID, binding, route, false, authorized, true, 7, false))
                precondition(reads == 0 && gate.stamp == nil)

                // Exact identity and credential checks fail closed without a stamp.
                snapshot = NiuKqiCredentialSnapshot(vehicle: unbound, status: errSecSuccess, revision: revision)
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == 1 && gate.stamp == nil)
                snapshot = NiuKqiCredentialSnapshot(vehicle: wrongPeer, status: errSecSuccess, revision: revision)
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == 2 && gate.stamp == nil)
                snapshot = NiuKqiCredentialSnapshot(vehicle: changedRecord, status: errSecSuccess, revision: revision)
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == 3 && gate.stamp == nil)
                snapshot = NiuKqiCredentialSnapshot(vehicle: saved, status: errSecItemNotFound, revision: revision)
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == 4 && gate.stamp == nil)
                snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                    status: errSecSuccess, revision: revision)
                precondition(!evaluate(adapterID, binding, route, true, authorized, false, 7, false))
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, nil, false))
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, 8, false))
                precondition(!evaluate(adapterID, binding, nil, true, authorized, true, 7, false))
                precondition(reads == 4 && gate.stamp == nil)

                // First unlocked check validates once for the exact route.
                precondition(evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == 5)
                precondition(gate.stamp?.adapterID == adapterID)
                precondition(gate.stamp?.route == route)
                precondition(gate.stamp?.vaultRevision == revision)

                // Many unlocked and locked status polls reuse the grant with no reads.
                for _ in 0..<500 {
                    precondition(evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                }
                for _ in 0..<500 {
                    precondition(evaluate(adapterID, binding, route, false, authorized, true, 7, false))
                }
                precondition(reads == 5)

                // Fresh sensitive write validation refuses while locked and clears reuse.
                reestablishLocked(route)
                let readsBeforeLockedFresh = reads
                precondition(!evaluate(adapterID, binding, route, false, authorized, true, 7, true))
                precondition(reads == readsBeforeLockedFresh && gate.stamp == nil)

                reestablishLocked(route)
                snapshot = NiuKqiCredentialSnapshot(vehicle: changedRecord,
                    status: errSecSuccess, revision: revision)
                let readsBeforeFreshReject = reads
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, 7, true))
                precondition(reads == readsBeforeFreshReject + 1 && gate.stamp == nil)

                reestablishLocked(route)
                let readsBeforeFreshValid = reads
                precondition(evaluate(adapterID, binding, route, true, authorized, true, 7, true))
                precondition(reads == readsBeforeFreshValid + 1)
                let lockedAfterFresh = reads
                precondition(evaluate(adapterID, binding, route, false, authorized, true, 7, false))
                precondition(reads == lockedAfterFresh)

                // Route switches and adapter changes require fresh unlocked validation.
                reestablishLocked(route)
                let otherRoute: NiuHotspotGrantRoute = route == .phoneHotspot ? .compatibleWiFi : .phoneHotspot
                let readsBeforeRoute = reads
                precondition(evaluate(adapterID, binding, otherRoute, false, authorized, true, 7, false) == false)
                precondition(reads == readsBeforeRoute && gate.stamp == nil)

                reestablishLocked(route)
                let readsBeforeRouteUnlocked = reads
                precondition(evaluate(adapterID, binding, otherRoute, true, authorized, true, 7, false))
                precondition(reads == readsBeforeRouteUnlocked + 1)
                precondition(gate.stamp?.route == otherRoute)

                reestablishLocked(route)
                let readsBeforeAdapter = reads
                precondition(!evaluate(otherAdapterID, binding, route, false, authorized, true, 7, false))
                precondition(reads == readsBeforeAdapter && gate.stamp == nil)
                precondition(evaluate(otherAdapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == readsBeforeAdapter + 1 && gate.stamp?.adapterID == otherAdapterID)

                reestablishLocked(route)
                let readsBeforePeer = reads
                precondition(!evaluate(adapterID, otherPeerBinding, route, false, authorized, true, 7, false))
                precondition(reads == readsBeforePeer && gate.stamp == nil)

                reestablishLocked(route)
                let readsBeforeGeneration = reads
                precondition(!evaluate(adapterID, nextGenerationBinding, route, false, authorized, true, 8, false))
                precondition(reads == readsBeforeGeneration && gate.stamp == nil)

                reestablishLocked(route)
                let readsBeforeProtocol = reads
                precondition(!evaluate(adapterID, otherProtocolBinding, route, false, authorized, true, 7, false))
                precondition(reads == readsBeforeProtocol && gate.stamp == nil)

                reestablishLocked(route)
                let readsBeforeRevision = reads
                revision += 1
                precondition(!evaluate(adapterID, binding, route, false, authorized, true, 7, false))
                precondition(reads == readsBeforeRevision && gate.stamp == nil)
                revision = 5

                // Unlock revalidates; fresh readable denial or missing state revokes.
                reestablishLocked(route)
                snapshot = NiuKqiCredentialSnapshot(vehicle: changedRecord,
                    status: errSecSuccess, revision: revision)
                let readsBeforeUnlock = reads
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == readsBeforeUnlock + 1 && gate.stamp == nil)
                snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                    status: errSecSuccess, revision: revision)
                precondition(evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == readsBeforeUnlock + 2)

                reestablishLocked(route)
                let readsBeforeUnlockRevoked = reads
                snapshot = NiuKqiCredentialSnapshot(vehicle: nil,
                    status: errSecDecode, revision: revision)
                precondition(!evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == readsBeforeUnlockRevoked + 1 && gate.stamp == nil)

                // Missing/error status and explicit rejection/revocation deny.
                for status in [errSecItemNotFound, errSecDecode, errSecInteractionNotAllowed] {
                    gate.invalidate()
                    snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                        status: status, revision: revision)
                    let before = reads
                    precondition(!evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                    precondition(reads == before + 1 && gate.stamp == nil)
                }
                reestablishLocked(route)
                let readsBeforeRevocation = reads
                gate.invalidate()
                precondition(!evaluate(adapterID, binding, route, false, authorized, true, 7, false))
                precondition(reads == readsBeforeRevocation && gate.stamp == nil)
                snapshot = NiuKqiCredentialSnapshot(vehicle: saved,
                    status: errSecSuccess, revision: revision)
                precondition(evaluate(adapterID, binding, route, true, authorized, true, 7, false))
                precondition(reads == readsBeforeRevocation + 1)
            }
        }
    }

    static func v21SlowTimingChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        check(NiuBLEV21SlowSchedule.supports(model: .nxt2Citi2026, protocolVersion: 21)
                && NiuBLEV21SlowSchedule.supports(model: .nxt2Sport2026, protocolVersion: 21)
                && NiuBLEV21SlowSchedule.supports(model: .nxMarathon2026, protocolVersion: 21),
              "NXT2 Citi/Sport 2026 and NX Marathon 2026 v21 select slow pacing")
        for model in NiuPhotoModel.allCases
            where model != .nxt2Citi2026 && model != .nxt2Sport2026 && model != .nxMarathon2026 {
            check(!NiuBLEV21SlowSchedule.supports(model: model, protocolVersion: 21),
                  "other models keep existing v21 timing")
        }
        check(!NiuBLEV21SlowSchedule.supports(model: .nxt2Citi2026, protocolVersion: 20)
                && !NiuBLEV21SlowSchedule.supports(model: .nxt2Citi2026, protocolVersion: 10)
                && !NiuBLEV21SlowSchedule.supports(model: .nxt2Sport2026, protocolVersion: 20)
                && !NiuBLEV21SlowSchedule.supports(model: .nxt2Sport2026, protocolVersion: 10)
                && !NiuBLEV21SlowSchedule.supports(model: .nxMarathon2026, protocolVersion: 20)
                && !NiuBLEV21SlowSchedule.supports(model: .nxMarathon2026, protocolVersion: 10)
                && !NiuBLEV21SlowSchedule.supports(model: nil, protocolVersion: 21),
              "NXT2 Citi/Sport 2026 and NX Marathon 2026 slow pacing is v21-only")
        check(abs(NiuBLEV21SlowSchedule.remaining(0.160, startedAt: 1, now: 1.020) - 0.140) < 0.0001
                && NiuBLEV21SlowSchedule.remaining(0.160, startedAt: 1, now: 1.500) == 0,
              "slow pacing deducts elapsed wait time")
        var session = NiuBLEV21SlowPhotoSession()
        session.begin(at: 10)
        check(abs(session.initialDelayRemaining(at: 10.4) - 0.6) < 0.0001
                && !session.consumeInitialDelayIfDue(at: 10.999)
                && session.consumeInitialDelayIfDue(at: 11.001)
                && !session.consumeInitialDelayIfDue(at: 12)
                && session.initialDelayRemaining(at: 99) == 0,
              "initial session delay applies once and is consumed when due")
        session.begin(at: 20)
        session.reset()
        check(!session.initialDelayPending && session.initialDelayRemaining(at: 99) == 0,
              "stopped slow session cannot delay a later session")

        let peer = UUID()
        let context = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                                                      connectionGeneration: 11,
                                                      protocolVersion: 21)
        guard let wind = NiuWindPhotoChannel(context: context, mtu: 512, key: "") else {
            preconditionFailure("real v21 wind module for slow pacing")
        }
        let handoff = NiuBLEAuthorizedNavigationHandoff()
        check(handoff.resolve(context: context, moduleFactory: { _ in wind }) != nil,
              "real v21 provider binds for slow pacing")
        guard let provider = handoff.provider else {
            preconditionFailure("real v21 provider for slow pacing")
        }
        let channel = MockGatedNavigationChannel()
        channel.connectionGeneration = UInt32(context.connectionGeneration)
        channel.protocolVersion = 21
        channel.mtu = 512
        channel.maximumWriteLength = 509
        channel.navigationControlGate = provider
        channel.provider = provider
        var clock: TimeInterval = 0
        var scheduled: [(delay: TimeInterval, action: () -> Void)] = []
        var canceled = Set<Int>()
        let transport = NiuBLEProjectionNavigationTransport(
            channel: channel, timeout: 2, now: { clock },
            slowPacingScheduler: { delay, action in
                scheduled.append((delay, action))
                let index = scheduled.count - 1
                return { _ = canceled.insert(index) }
            })
        let integration = NiuBLEAuthorizedIntegration(transportProvider: { transport })
        let jpeg = Data([0xFF, 0xD8]) + Data(repeating: 0x22, count: 1200) + Data([0xFF, 0xD9])
        let image = NiuBLEPreparedNavigationImage(jpegData: jpeg, width: 345, height: 255)
        let profile = NiuAdaptiveNavigationImageProfile(width: 345, height: 255, chunkGroupSize: 30,
                                                        maximumFileBytes: 9216, userPayloadLimit: 494)
        let policy = NiuBLEFileChecksumPolicy(versionTableV3: true, versionTableV4: false)
        let chunkCount = NiuBLEProjectionFraming.chunkCount(
            byteLength: image.byteCount, payloadBudget: NiuAdaptiveNavigationImageProfile.v21MaximumPayload)
        check(chunkCount == 3, "slow pacing fixture has three chunks")
        func v21ControlReply(_ subtype: Int) -> Data {
            var frame = Data([0x5A, 0xA5, 0x00, 0x05, 0x8D, 0x12, UInt8(subtype)])
            let sum = frame.reduce(0) { ($0 + Int($1)) & 0xFF }
            frame.append(UInt8(sum))
            frame.append(0x96)
            return frame
        }
        func v21ChunkAck(_ index: UInt16) -> Data {
            let encoded = try! NiuBLEProjectionInnerAckCodec.encode(
                echoedIndex: UInt32(index), status: .success)
            var frame = Data([0x5A, 0xA5, 0x00, 23, 0x8D, 0x12, 0x03])
            let value = UInt32(index)
            frame.append(UInt8(truncatingIfNeeded: value >> 24))
            frame.append(UInt8(truncatingIfNeeded: value >> 16))
            frame.append(UInt8(truncatingIfNeeded: value >> 8))
            frame.append(UInt8(truncatingIfNeeded: value))
            frame.append(contentsOf: encoded.dropFirst(4))
            let sum = frame.reduce(0) { ($0 + Int($1)) & 0xFF }
            frame.append(UInt8(sum))
            frame.append(0x96)
            return frame
        }
        try! integration.sendImage(image, profile: profile, acknowledgementTimeout: 0.5,
                                   requireCompatibleHeader: false, fileChecksumPolicy: policy, now: clock,
                                   photoModel: .nxt2Citi2026, persistentCompatibilitySession: false,
                                   compatibilityIntervalProvider: nil)
        check(channel.writtenFrames.count == 1 && transport.pendingWriteCount == chunkCount + 1
                && scheduled.isEmpty,
              "real v21 writes start only and queues info/chunks before ACK")
        clock = 0.050
        check(channel.writtenFrames.count == 1 && scheduled.isEmpty,
              "start write completion alone never releases image info")
        provider.receiveNavigationNotification(v21ControlReply(1))
        check(channel.writtenFrames.count == 1 && scheduled.count == 1
                && abs(scheduled[0].delay - 0.110) < 0.0005,
              "start business ACK releases info only after remaining 160ms")
        clock = 0.1605
        scheduled[0].action()
        check(channel.writtenFrames.count == 2 && scheduled.count == 1,
              "info writes after 160ms and stays gated for its own ACK")
        clock = 0.170
        provider.receiveNavigationNotification(v21ControlReply(2))
        check(channel.writtenFrames.count == 2 && scheduled.count == 2
                && abs(scheduled[1].delay - 0.090) < 0.0005,
              "info business ACK releases first chunk only after remaining 260ms")
        clock = 0.2605
        scheduled[1].action()
        check(channel.writtenFrames.count == 3 && scheduled.count == 3
                && abs(scheduled[2].delay - 0.018) < 0.0005,
              "first chunk starts at 260ms and next chunk waits 18ms")
        clock = 0.279
        scheduled[2].action()
        check(channel.writtenFrames.count == 4 && scheduled.count == 4
                && abs(scheduled[3].delay - 0.018) < 0.0005,
              "subsequent slow v21 chunks keep 18ms spacing")
        clock = 0.298
        scheduled[3].action()
        check(channel.writtenFrames.count == 5 && scheduled.count == 4,
              "all queued v21 chunks write once with spacing")
        let tailAck = v21ChunkAck(UInt16(chunkCount - 1))
        let parsedTail = provider.parseNavigationAcknowledgement(
            tailAck, sessionToken: transport.sessionToken)
        check(parsedTail != nil, "slow v21 parses strict group-tail business ACK")
        clock = 0.310
        try! integration.receive(parsedTail!, now: clock)
        check(integration.lastResult?.completed == true && !integration.isTransferActive,
              "slow v21 completes only after group-tail business ACK")

        let writesBeforeSecond = channel.writtenFrames.count
        clock = 1.000
        try! integration.sendImage(image, profile: profile, acknowledgementTimeout: 0.5,
                                   requireCompatibleHeader: false, fileChecksumPolicy: policy, now: clock,
                                   photoModel: .nxt2Sport2026, persistentCompatibilitySession: false,
                                   compatibilityIntervalProvider: nil)
        check(channel.writtenFrames.count == writesBeforeSecond + 1
                && transport.pendingWriteCount == chunkCount + 1 && scheduled.count == 4,
              "second Sport slow photo starts with queued info/chunks behind start")
        clock = 1.100
        provider.receiveNavigationNotification(v21ControlReply(1))
        check(channel.writtenFrames.count == writesBeforeSecond + 1 && scheduled.count == 5
                && abs(scheduled[4].delay - 0.060) < 0.0005,
              "second Sport photo info waits only remaining time to 160ms")
        clock = 1.1605
        scheduled[4].action()
        check(channel.writtenFrames.count == writesBeforeSecond + 2 && scheduled.count == 5,
              "second Sport photo info still waits for info ACK before chunks")
        clock = 1.400
        provider.receiveNavigationNotification(v21ControlReply(2))
        check(channel.writtenFrames.count == writesBeforeSecond + 3 && scheduled.count == 6
                && abs(scheduled[5].delay - 0.018) < 0.0005,
              "late Sport info ACK starts first chunk immediately without extra sleep")
        let staleAction = scheduled[5].action
        let writesBeforeStop = channel.writtenFrames.count
        integration.stop()
        check(!integration.isTransferActive && channel.writtenFrames.count == writesBeforeStop
                && !canceled.isEmpty && transport.pendingWriteCount == 0,
              "stop cancels slow pacing and clears queued writes")
        clock = 5
        staleAction()
        check(channel.writtenFrames.count == writesBeforeStop && transport.pendingWriteCount == 0
                && transport.state == .idle,
              "stale slow pacing callback cannot write after stop")

        func probe(_ version: Int, _ model: NiuPhotoModel) -> (writes: Int, scheduled: Int) {
            let probeChannel = MockMixedChannel()
            probeChannel.protocolVersion = version
            probeChannel.mtu = 512
            probeChannel.maximumWriteLength = 509
            var probeScheduled = 0
            let probeTransport = NiuBLEProjectionNavigationTransport(
                channel: probeChannel, timeout: 5, now: { 0 },
                slowPacingScheduler: { _, _ in
                    probeScheduled += 1
                    return {}
                })
            let probeIntegration = NiuBLEAuthorizedIntegration(transportProvider: { probeTransport })
            do {
                try probeIntegration.sendImage(image, profile: profile, acknowledgementTimeout: 0.5,
                                               requireCompatibleHeader: false, fileChecksumPolicy: policy,
                                               now: 0, photoModel: model,
                                               persistentCompatibilitySession: false,
                                               compatibilityIntervalProvider: nil)
            } catch {
                return (-1, probeScheduled)
            }
            return (probeChannel.writes.count, probeScheduled)
        }
        let otherModel = probe(21, .wind)
        check(otherModel.writes > 0 && otherModel.scheduled == 0,
              "other models do not arm slow pacing")
        let otherProtocol = probe(20, .nxt2Citi2026)
        check(otherProtocol.writes > 0 && otherProtocol.scheduled == 0,
              "NXT2 Citi 2026 over v20 does not arm slow pacing")
        let sportProtocol = probe(20, .nxt2Sport2026)
        check(sportProtocol.writes > 0 && sportProtocol.scheduled == 0,
              "NXT2 Sport 2026 over v20 does not arm slow pacing")
        handoff.invalidate()
    }

    static func transportStrategyChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        let defaults20 = NiuBLETransportProfile(protocolVersion: 20)
        let defaults21 = NiuBLETransportProfile(protocolVersion: 21)
        check(defaults20.strategy == .automatic && defaults21.strategy == .automatic,
              "strategy defaults to automatic")
        check(defaults20.compatibilityMaximumJPEGBytes == 3500 &&
                defaults20.compatibilityFirstImageWaitMilliseconds == 1300 &&
                defaults20.compatibilityInfoOffsetMilliseconds == 150 &&
                defaults20.compatibilityFirstChunkOffsetMilliseconds == 240 &&
                defaults20.compatibilityChunkSpacingMilliseconds == 16 &&
                defaults20.compatibilityRefreshIntervalMilliseconds == 450 &&
                defaults20.businessReceiptTimeoutMilliseconds == 4000,
              "v20 compatibility defaults match legacy Play timing")
        check(defaults21.compatibilityFirstImageWaitMilliseconds == 1000 &&
                defaults21.compatibilityInfoOffsetMilliseconds == 160 &&
                defaults21.compatibilityFirstChunkOffsetMilliseconds == 260 &&
                defaults21.compatibilityChunkSpacingMilliseconds == 18 &&
                defaults21.compatibilityRefreshIntervalMilliseconds == 2000 &&
                defaults21.staticFrameKeepAliveIntervalMilliseconds == 2000 &&
                defaults21.overlayCleanupIntervalMilliseconds == 5000 &&
                defaults21.autoSwitchOnReceiptTimeout && !defaults21.v21AutoNavigationLifecycle &&
                !defaults21.staticFrameKeepAliveEnabled && !defaults21.overlayCleanupEnabled,
              "v21 compatibility, enabled-by-default same-version fallback and optional feature defaults are safe")
        check(defaults20.validate().isValid && defaults21.validate().isValid,
              "default profiles validate")

        func resolved(_ profile: NiuBLETransportProfile?, _ model: NiuPhotoModel,
                      _ version: Int) -> NiuBLETransportResolution {
            NiuBLETransportStrategyResolver.resolve(profile: profile,
                                                    model: model,
                                                    liveProtocolVersion: version)
        }
        let play20 = resolved(nil, .play, 20)
        check(play20.requested == .automatic && play20.effective == .compatible &&
                !play20.usesSavedProfile && play20.reason.contains("Play"),
              "auto keeps NXT Play 2024 live20 compatible by default")
        check(resolved(nil, .play, 21).effective == .standard,
              "Play over live21 is standard")
        var standardPlay = defaults20
        standardPlay.strategy = .standard
        for model in [NiuPhotoModel.nxWindPlus, .fxWindPlus] {
            let defaultCompat = resolved(nil, model, 20)
            check(defaultCompat.requested == .automatic &&
                    defaultCompat.effective == .compatible &&
                    defaultCompat.reason.contains("08 参数"),
                  "NX/FX Wind Plus live20 defaults to Play-like 08 compatibility")
            check(resolved(nil, model, 21).effective == .standard,
                  "NX/FX Wind Plus live21 follows standard without forcing 20")
            check(resolved(standardPlay, model, 20).effective == .standard,
                  "manual standard overrides NX/FX Wind Plus default compatibility")
            var rememberedCompat = defaults21
            rememberedCompat.rememberedStrategy = .compatible
            rememberedCompat.compatibilityConfirmedUsable = false
            check(resolved(rememberedCompat, model, 21).effective == .standard,
                  "old remembered compatible does not override the automatic 21 table")
            var rememberedCompat20 = defaults20
            rememberedCompat20.rememberedStrategy = .compatible
            rememberedCompat20.compatibilityConfirmedUsable = false
            check(resolved(rememberedCompat20, model, 20).effective == .compatible,
                  "old remembered value cannot change NX/FX Plus live20 automatic compatibility")
            var rememberedStandard = defaults20
            rememberedStandard.rememberedStrategy = .standard
            rememberedStandard.compatibilityConfirmedUsable = false
            check(resolved(rememberedStandard, model, 20).effective == .compatible,
                  "old remembered standard does not override NX/FX Plus live20 default compatibility")
        }
        check(resolved(nil, .nxt2Citi2026, 21).effective == .standard &&
                resolved(nil, .nxt2Citi2026, 21).reason.contains("慢节奏") &&
                resolved(nil, .nxt2Sport2026, 21).effective == .standard &&
                resolved(nil, .nxMarathon2026, 21).effective == .standard &&
                resolved(nil, .nxMarathon2026, 21).reason.contains("慢节奏"),
              "NXT2 2026 and NX Marathon 2026 live21 keep mainline slow pacing plus standard")
        for model in NiuPhotoModel.allCases
            where model != .play && model != .nxWindPlus && model != .fxWindPlus {
            check(resolved(nil, model, 20).effective == .standard &&
                    resolved(nil, model, 21).effective == .standard,
                  "other models default to standard")
        }
        check(NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .wind, liveProtocolVersion: 20) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .fxWind, liveProtocolVersion: 20) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .nltCiti2025, liveProtocolVersion: 20) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .mtSport2026, liveProtocolVersion: 21) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .nxt2Citi2026, liveProtocolVersion: 21) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .nxt2Sport2026, liveProtocolVersion: 21) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .nxMarathon2026, liveProtocolVersion: 21) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .fxtSport, liveProtocolVersion: 20) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .fxtSport, liveProtocolVersion: 21) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .nxtSport, liveProtocolVersion: 20) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .nxtSport, liveProtocolVersion: 21) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .play, liveProtocolVersion: 20) == .compatible &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .nxWindPlus, liveProtocolVersion: 20) == .compatible &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .fxWindPlus, liveProtocolVersion: 20) == .compatible &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .play, liveProtocolVersion: 21) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .nxWindPlus, liveProtocolVersion: 21) == .standard &&
                NiuBLETransportStrategyResolver.defaultAutomaticStrategy(model: .fxWindPlus, liveProtocolVersion: 21) == .standard,
              "automatic strategy table covers all built-in models and custom live21 standard")
        check(resolved(standardPlay, .play, 20).effective == .standard,
              "manual standard overrides Play default compatibility")
        var compatibleWind = defaults21
        compatibleWind.strategy = .compatible
        check(resolved(compatibleWind, .wind, 21).effective == .compatible &&
                resolved(compatibleWind, .wind, 21).requested == .compatible,
              "manual compatibility works on live21 trial")
        var confirmed = defaults20
        confirmed.strategy = .automatic
        confirmed.rememberedStrategy = .compatible
        confirmed.compatibilityConfirmedUsable = false
        check(resolved(confirmed, .wind, 20).effective == .standard &&
                !resolved(confirmed, .wind, 20).reason.contains("手动记住"),
              "automatic ignores an old remembered compatible strategy")
        var rememberedStandard = defaults21
        rememberedStandard.rememberedStrategy = .standard
        rememberedStandard.compatibilityConfirmedUsable = false
        check(resolved(rememberedStandard, .wind, 21).effective == .standard &&
                !resolved(rememberedStandard, .wind, 21).reason.contains("手动记住"),
              "automatic ignores an old remembered standard strategy")
        var ignoredRememberedPlay = defaults20
        ignoredRememberedPlay.rememberedStrategy = .standard
        ignoredRememberedPlay.compatibilityConfirmedUsable = false
        check(resolved(ignoredRememberedPlay, .play, 20).effective == .compatible,
              "automatic model table priority is not changed by an old remembered standard")
        var cleared = defaults20
        cleared.rememberedStrategy = nil
        cleared.compatibilityConfirmedUsable = false
        check(resolved(cleared, .play, 20).effective == .compatible &&
                resolved(cleared, .wind, 20).effective == .standard,
              "automatic defaults remain the model table with or without remembered values")
        var legacyConfirmed = defaults20
        legacyConfirmed.compatibilityConfirmedUsable = true
        check(resolved(legacyConfirmed, .wind, 20).effective == .standard,
              "legacy compatibility confirmation no longer overrides the automatic table")
        let invalidRemembered = {
            var profile = defaults20
            profile.rememberedStrategy = .automatic
            return profile
        }()
        check(!invalidRemembered.isValid,
              "automatic cannot be stored as a remembered usable strategy")
        check(resolved(defaults21, .wind, 10).effective == .standard &&
                !resolved(defaults21, .wind, 10).compatibilitySupported,
              "protocol 10 is unaffected")

        let baseProfile = NiuAdaptiveNavigationImageProfile(width: 345, height: 255,
                                                            chunkGroupSize: 30,
                                                            maximumFileBytes: 9216,
                                                            userPayloadLimit: 501)
        var compatLimited = defaults21
        compatLimited.compatibilityMaximumJPEGBytes = 4096
        check(compatLimited.applying(to: baseProfile, effectiveStrategy: .compatible).maximumFileBytes == 4096 &&
                compatLimited.applying(to: baseProfile, effectiveStrategy: .standard).maximumFileBytes == 9216,
              "compatibility JPEG limit only applies to the compatible route")
        var autoSwitchProfile = defaults21
        autoSwitchProfile.autoSwitchOnReceiptTimeout = true
        let autoSwitchResolution = resolved(autoSwitchProfile, .wind, 21)
        check(autoSwitchResolution.effective == .standard &&
                autoSwitchProfile.applying(to: baseProfile,
                                           effectiveStrategy: autoSwitchResolution.effective).maximumFileBytes == 9216,
              "enabling auto-switch never precompresses standard mode to the 3500B compatibility cap")
        check(autoSwitchProfile.autoSwitchOnReceiptTimeout &&
                autoSwitchProfile.validate().isValid,
              "auto-switch option defaults on and stays editable in automatic mode")
        autoSwitchProfile.autoSwitchOnReceiptTimeout = false
        check(!autoSwitchProfile.autoSwitchOnReceiptTimeout &&
                autoSwitchProfile.validate().isValid,
              "auto-switch option can still be explicitly turned off")
        for preset in NiuBLETransportProfile.jpegSizePresets {
            var profile = defaults21
            profile.compatibilityMaximumJPEGBytes = preset
            check(profile.isValid, "JPEG size preset \(preset) validates")
        }

        var badOrdering = defaults21
        badOrdering.compatibilityInfoOffsetMilliseconds = 260
        badOrdering.compatibilityFirstChunkOffsetMilliseconds = 240
        check(!badOrdering.isValid &&
                badOrdering.validate().error(for: .compatibilityFirstChunkOffsetMilliseconds) != nil,
              "first chunk offset cannot precede info offset")
        var equalOrdering = defaults21
        equalOrdering.compatibilityInfoOffsetMilliseconds = 260
        equalOrdering.compatibilityFirstChunkOffsetMilliseconds = 260
        check(!equalOrdering.isValid, "info offset must be strictly earlier than first chunk")
        var separateMax = defaults21
        separateMax.compatibilityInfoOffsetMilliseconds = 4999
        separateMax.compatibilityFirstChunkOffsetMilliseconds = 5000
        check(separateMax.isValid, "info 4999ms strictly before first chunk 5000ms is valid")
        var infoMax = defaults21
        infoMax.compatibilityInfoOffsetMilliseconds = 5000
        infoMax.compatibilityFirstChunkOffsetMilliseconds = 5001
        check(!infoMax.isValid, "info offset over 5000ms is rejected")
        var infoBoundary = defaults21
        infoBoundary.compatibilityInfoOffsetMilliseconds = 5000
        infoBoundary.compatibilityFirstChunkOffsetMilliseconds = 5000
        check(!infoBoundary.isValid, "5000ms info offset needs a later first chunk offset")
        var badJPEG = defaults21
        badJPEG.compatibilityMaximumJPEGBytes = 512
        check(!badJPEG.isValid, "compatibility JPEG under 1024 bytes is rejected")
        var badSpacing = defaults21
        badSpacing.compatibilityChunkSpacingMilliseconds = 1001
        check(!badSpacing.isValid, "chunk spacing over limit is rejected")
        var minSpacing = defaults21
        minSpacing.compatibilityChunkSpacingMilliseconds = 1
        check(minSpacing.isValid, "chunk spacing 1ms is valid")
        var zeroSpacing = defaults21
        zeroSpacing.compatibilityChunkSpacingMilliseconds = 0
        check(!zeroSpacing.isValid, "chunk spacing 0ms is rejected")
        var maxTimeout = defaults21
        maxTimeout.businessReceiptTimeoutMilliseconds = 10000
        check(maxTimeout.isValid, "receipt timeout 10000ms is valid")
        var overTimeout = defaults21
        overTimeout.businessReceiptTimeoutMilliseconds = 10001
        check(!overTimeout.isValid, "receipt timeout over 10000ms is rejected")
        var underTimeout = defaults21
        underTimeout.businessReceiptTimeoutMilliseconds = 199
        check(!underTimeout.isValid, "receipt timeout under 200ms is rejected")
        var minTimeout = defaults21
        minTimeout.businessReceiptTimeoutMilliseconds = 200
        check(minTimeout.isValid, "receipt timeout 200ms is valid")
        var keepAliveMin = defaults21
        keepAliveMin.staticFrameKeepAliveIntervalMilliseconds = 500
        var keepAliveLow = defaults21
        keepAliveLow.staticFrameKeepAliveIntervalMilliseconds = 499
        var keepAliveMax = defaults21
        keepAliveMax.staticFrameKeepAliveIntervalMilliseconds = 60000
        var keepAliveHigh = defaults21
        keepAliveHigh.staticFrameKeepAliveIntervalMilliseconds = 60001
        check(keepAliveMin.isValid && keepAliveMax.isValid &&
                !keepAliveLow.isValid && !keepAliveHigh.isValid,
              "static keepalive interval range is 500...60000ms")
        var cleanupMin = defaults21
        cleanupMin.overlayCleanupIntervalMilliseconds = 1000
        var cleanupLow = defaults21
        cleanupLow.overlayCleanupIntervalMilliseconds = 999
        var cleanupMax = defaults21
        cleanupMax.overlayCleanupIntervalMilliseconds = 60000
        var cleanupHigh = defaults21
        cleanupHigh.overlayCleanupIntervalMilliseconds = 60001
        check(cleanupMin.isValid && cleanupMax.isValid &&
                !cleanupLow.isValid && !cleanupHigh.isValid,
              "overlay cleanup interval range is 1000...60000ms")
        var firstWaitMin = defaults21
        firstWaitMin.compatibilityFirstImageWaitMilliseconds = 0
        var firstWaitMax = defaults21
        firstWaitMax.compatibilityFirstImageWaitMilliseconds = 10000
        var firstWaitHigh = defaults21
        firstWaitHigh.compatibilityFirstImageWaitMilliseconds = 10001
        check(firstWaitMin.isValid && firstWaitMax.isValid && !firstWaitHigh.isValid,
              "first image wait range is 0...10000ms")
        var infoMin = defaults21
        infoMin.compatibilityInfoOffsetMilliseconds = 0
        var infoZeroChunk = defaults21
        infoZeroChunk.compatibilityInfoOffsetMilliseconds = 0
        infoZeroChunk.compatibilityFirstChunkOffsetMilliseconds = 1
        check(infoMin.isValid && infoZeroChunk.isValid, "info offset 0ms is valid with a later first chunk")
        var chunkMin = defaults21
        chunkMin.compatibilityFirstChunkOffsetMilliseconds = 1
        chunkMin.compatibilityInfoOffsetMilliseconds = 0
        var chunkZero = defaults21
        chunkZero.compatibilityFirstChunkOffsetMilliseconds = 0
        check(chunkMin.isValid && !chunkZero.isValid, "first chunk offset range starts at 1ms")
        var refreshMin = defaults21
        refreshMin.compatibilityRefreshIntervalMilliseconds = 100
        var refreshLow = defaults21
        refreshLow.compatibilityRefreshIntervalMilliseconds = 99
        var refreshMax = defaults21
        refreshMax.compatibilityRefreshIntervalMilliseconds = 60000
        var refreshHigh = defaults21
        refreshHigh.compatibilityRefreshIntervalMilliseconds = 60001
        check(refreshMin.isValid && refreshMax.isValid &&
                !refreshLow.isValid && !refreshHigh.isValid,
              "compatibility refresh interval range is 100...60000ms")
        var jpegMin = defaults21
        jpegMin.compatibilityMaximumJPEGBytes = 1024
        var jpegMax = defaults21
        jpegMax.compatibilityMaximumJPEGBytes = 9216
        var jpegHigh = defaults21
        jpegHigh.compatibilityMaximumJPEGBytes = 9217
        check(jpegMin.isValid && jpegMax.isValid && !jpegHigh.isValid,
              "compatibility JPEG cap range is 1024...9216 bytes")

        guard let timing20 = NiuBLECompatibilityTiming.make(profile: defaults20,
                                                            model: .play,
                                                            liveProtocolVersion: 20),
              let timing20Generic = NiuBLECompatibilityTiming.make(profile: defaults20,
                                                                   model: .wind,
                                                                   liveProtocolVersion: 20),
              let timing21 = NiuBLECompatibilityTiming.make(profile: defaults21,
                                                            model: .nxt2Citi2026,
                                                            liveProtocolVersion: 21) else {
            preconditionFailure("compatibility timing must derive from valid profiles")
        }
        check(timing20.playInitialization && timing20.overlayCleanupEnabled &&
                !timing20.overlayRequiresConfirmedV21Entry && !timing20.overlayOnlyWhenIdle &&
                timing20.firstImageWaitMilliseconds == 1300 &&
                timing20.infoOffsetMilliseconds == 150 &&
                timing20.firstChunkOffsetMilliseconds == 240 &&
                timing20.chunkSpacingMilliseconds == 16,
              "Play20 timing preserves verified initialization and overlay")
        check(!timing20Generic.playInitialization && !timing20Generic.overlayCleanupEnabled &&
                timing20Generic.chunkTargetInterval &&
                timing20.writeTimeoutMilliseconds == 4000 &&
                timing20Generic.writeTimeoutMilliseconds == 4000,
              "generic v20 compatibility skips Play-only initialization/overlay and keeps 4000ms write timeout")
        var timeoutProfile20 = defaults20
        timeoutProfile20.businessReceiptTimeoutMilliseconds = 750
        guard let timing20Configured = NiuBLECompatibilityTiming.make(profile: timeoutProfile20,
                                                                      model: .nxWindPlus,
                                                                      liveProtocolVersion: 20) else {
            preconditionFailure("configured compatibility timing")
        }
        check(timing20Configured.writeTimeoutMilliseconds == 750 &&
                timing20Configured != timing20Generic,
              "editable business receipt timeout is carried into compatibility scheduling")
        guard let timingPlus20 = NiuBLECompatibilityTiming.make(profile: defaults20,
                                                                model: .nxWindPlus,
                                                                liveProtocolVersion: 20),
              let timingFxPlus20 = NiuBLECompatibilityTiming.make(profile: defaults20,
                                                                   model: .fxWindPlus,
                                                                   liveProtocolVersion: 20) else {
            preconditionFailure("NX/FX Wind Plus timing")
        }
        check(!timingPlus20.playInitialization && !timingPlus20.overlayCleanupEnabled &&
                !timingFxPlus20.playInitialization && !timingFxPlus20.overlayCleanupEnabled &&
                timingPlus20.firstImageWaitMilliseconds == 1300 &&
                timingPlus20.infoOffsetMilliseconds == 150 &&
                timingPlus20.firstChunkOffsetMilliseconds == 240 &&
                timingPlus20.chunkSpacingMilliseconds == 16 &&
                timingPlus20.chunkTargetInterval,
              "NX/FX Plus reuse only v20 photo compatibility scheduling, never Play init/overlay")
        check(!timing21.playInitialization && !timing21.overlayCleanupEnabled &&
                timing21.overlayRequiresConfirmedV21Entry && timing21.overlayOnlyWhenIdle &&
                !timing21.chunkTargetInterval && timing21.refreshIntervalMilliseconds == 2000,
              "v21 compatibility timing does not run Play initialization and gates overlay")
        check(timing20.startIntervalMilliseconds(chunks: 6, userIntervalMilliseconds: 300) == 450 &&
                timing20.startIntervalMilliseconds(chunks: 7, userIntervalMilliseconds: 300) == 550 &&
                timing20.startIntervalMilliseconds(chunks: 9, userIntervalMilliseconds: 300) == 650 &&
                timing20.startIntervalMilliseconds(chunks: 9, userIntervalMilliseconds: 2000) == 2000,
              "v20 compatibility keeps chunk-based 450/550/650 pacing as a floor")
        check(timing21.startIntervalMilliseconds(chunks: 2, userIntervalMilliseconds: 300) == 2000 &&
                timing21.startIntervalMilliseconds(chunks: 2, userIntervalMilliseconds: 2500) == 2500,
              "v21 compatibility uses editable 2000ms refresh interval as a floor")
        var overlay21 = defaults21
        overlay21.overlayCleanupEnabled = true
        guard let timing21Overlay = NiuBLECompatibilityTiming.make(profile: overlay21,
                                                                   model: .nxt2Citi2026,
                                                                   liveProtocolVersion: 21) else {
            preconditionFailure("v21 overlay timing")
        }
        check(timing21Overlay.overlayCleanupEnabled &&
                timing21Overlay.overlayRequiresConfirmedV21Entry &&
                timing21Overlay.overlayFirstMilliseconds == 900 &&
                timing21Overlay.overlayIntervalMilliseconds == 5000,
              "v21 overlay cleanup is opt-in at 900ms then editable period")

        let suiteName = "NiuBLEProjectionSmoke.transportStore." + UUID().uuidString
        guard let isolatedDefaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("isolated UserDefaults")
        }
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        let store = NiuBLETransportProfileStore(defaults: isolatedDefaults)
        let digestA = String(repeating: "a", count: 64)
        let digestB = String(repeating: "b", count: 64)
        var profile20Saved = defaults20
        profile20Saved.strategy = .standard
        var profile21Saved = defaults21
        profile21Saved.strategy = .compatible
        profile21Saved.rememberedStrategy = .compatible
        profile21Saved.compatibilityConfirmedUsable = false
        var plusProfile = defaults20
        plusProfile.strategy = .automatic
        plusProfile.rememberedStrategy = .standard
        check(store.save(profile20Saved, for: digestA, model: .play, protocolVersion: 20) &&
                store.save(profile21Saved, for: digestA, model: .play, protocolVersion: 21) &&
                store.save(profile21Saved, for: digestA, model: .nxt2Citi2026, protocolVersion: 21) &&
                store.save(plusProfile, for: digestA, model: .nxWindPlus, protocolVersion: 20) &&
                store.save(plusProfile, for: digestB, model: .fxWindPlus, protocolVersion: 20),
              "profiles save per digest/model/protocol")
        check(store.profile(for: digestA, model: .play, protocolVersion: 20) == profile20Saved &&
                store.profile(for: digestA, model: .play, protocolVersion: 21) == profile21Saved &&
                store.profile(for: digestA, model: .nxt2Citi2026, protocolVersion: 21) == profile21Saved &&
                store.profile(for: digestA, model: .nxWindPlus, protocolVersion: 20) == plusProfile &&
                store.profile(for: digestB, model: .fxWindPlus, protocolVersion: 20) == plusProfile,
              "profiles load only their exact digest/model/protocol key")
        check(store.profile(for: digestA, model: .wind, protocolVersion: 21) == nil &&
                store.profile(for: digestB, model: .play, protocolVersion: 20) == nil &&
                store.profile(for: digestA, model: .fxWindPlus, protocolVersion: 20) == nil &&
                store.profile(for: digestB, model: .nxWindPlus, protocolVersion: 20) == nil,
              "profiles do not leak across models/devices")
        var invalidSaved = defaults21
        invalidSaved.compatibilityFirstChunkOffsetMilliseconds = 10
        check(!store.save(invalidSaved, for: digestA, model: .wind, protocolVersion: 21) &&
                !store.save(profile20Saved, for: digestA, model: .wind, protocolVersion: 21) &&
                !store.save(profile20Saved, for: digestA, model: .wind, protocolVersion: 10) &&
                !store.save(profile20Saved, for: digestA + "|", model: .play, protocolVersion: 20),
              "store rejects invalid profiles, mismatched protocol and unsafe digest keys")
        store.remove(for: digestA, model: .play, protocolVersion: 20)
        check(store.profile(for: digestA, model: .play, protocolVersion: 20) == nil &&
                store.profile(for: digestA, model: .play, protocolVersion: 21) == profile21Saved,
              "single remove only clears the matching profile")
        var profileB = defaults20
        profileB.strategy = .compatible
        check(store.save(profileB, for: digestB, model: .play, protocolVersion: 20), "other device save")
        store.removeAll(for: digestA)
        check(store.profile(for: digestA, model: .play, protocolVersion: 21) == nil &&
                store.profile(for: digestA, model: .nxt2Citi2026, protocolVersion: 21) == nil &&
                store.profile(for: digestA, model: .nxWindPlus, protocolVersion: 20) == nil &&
                store.profile(for: digestB, model: .play, protocolVersion: 20) == profileB &&
                store.profile(for: digestB, model: .fxWindPlus, protocolVersion: 20) == plusProfile,
              "forgetting a device clears all its profiles without touching other devices")
        var modelDefault = defaults21
        modelDefault.strategy = .compatible
        modelDefault.autoSwitchOnReceiptTimeout = false
        modelDefault.staticFrameKeepAliveEnabled = true
        modelDefault.staticFrameKeepAliveIntervalMilliseconds = 3_200
        modelDefault.v21AutoNavigationLifecycle = true
        modelDefault.overlayCleanupEnabled = true
        modelDefault.overlayCleanupIntervalMilliseconds = 7_000
        modelDefault.compatibilityMaximumJPEGBytes = 4_096
        modelDefault.compatibilityFirstImageWaitMilliseconds = 888
        modelDefault.compatibilityInfoOffsetMilliseconds = 111
        modelDefault.compatibilityFirstChunkOffsetMilliseconds = 222
        modelDefault.compatibilityChunkSpacingMilliseconds = 20
        modelDefault.compatibilityRefreshIntervalMilliseconds = 1_700
        modelDefault.businessReceiptTimeoutMilliseconds = 2_500
        check(store.saveModel(modelDefault, for: .mtSport2026, protocolVersion: 21) &&
                store.modelProfile(for: .mtSport2026, protocolVersion: 21) == modelDefault &&
                store.effectiveProfile(for: digestA, model: .mtSport2026, protocolVersion: 21) == modelDefault &&
                store.effectiveProfile(for: nil, model: .mtSport2026, protocolVersion: 21) == modelDefault &&
                store.effectiveProfile(for: digestB, model: .nstCiti2026, protocolVersion: 21) == nil,
              "model-level advanced defaults apply across devices and stay isolated by model/protocol")
        var deviceOverride = defaults21
        deviceOverride.strategy = .standard
        deviceOverride.businessReceiptTimeoutMilliseconds = 1_500
        check(store.save(deviceOverride, for: digestA, model: .mtSport2026, protocolVersion: 21) &&
                store.effectiveProfile(for: digestA, model: .mtSport2026, protocolVersion: 21) == deviceOverride &&
                store.effectiveProfile(for: digestB, model: .mtSport2026, protocolVersion: 21) == modelDefault &&
                store.modelProfile(for: .mtSport2026, protocolVersion: 21) == modelDefault,
              "device override wins while the model default remains unchanged")
        store.remove(for: digestA, model: .mtSport2026, protocolVersion: 21)
        check(store.effectiveProfile(for: digestA, model: .mtSport2026, protocolVersion: 21) == modelDefault,
              "clearing the device override follows the model default again")
        var invalidModel = modelDefault
        invalidModel.compatibilityFirstChunkOffsetMilliseconds = 10
        check(!store.saveModel(invalidModel, for: .mtSport2026, protocolVersion: 21) &&
                store.saveModel(modelDefault, for: .nstCiti2026, protocolVersion: 20) == false,
              "model store rejects invalid profiles and mismatched protocols")
        store.removeModel(for: .mtSport2026, protocolVersion: 21)
        check(store.modelProfile(for: .mtSport2026, protocolVersion: 21) == nil &&
                store.effectiveProfile(for: digestA, model: .mtSport2026, protocolVersion: 21) == nil,
              "removing model defaults falls back to built-in defaults")
        isolatedDefaults.set(Data([0x00, 0x01, 0x02]), forKey: NiuBLETransportProfileStore.storageKey)
        check(store.profile(for: digestB, model: .play, protocolVersion: 20) == nil,
              "corrupt storage fails closed")
        isolatedDefaults.set(Data([0x03, 0x02, 0x01]), forKey: NiuBLETransportProfileStore.modelStorageKey)
        check(store.modelProfile(for: .mtSport2026, protocolVersion: 21) == nil,
              "corrupt model storage fails closed")
    }

    static func compatibilitySessionChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        let defaults21 = NiuBLETransportProfile(protocolVersion: 21)
        var overlay21 = defaults21
        overlay21.overlayCleanupEnabled = true
        guard let timing21 = NiuBLECompatibilityTiming.make(profile: defaults21,
                                                            model: .nxt2Citi2026,
                                                            liveProtocolVersion: 21),
              let timing21Overlay = NiuBLECompatibilityTiming.make(profile: overlay21,
                                                                   model: .nxt2Citi2026,
                                                                   liveProtocolVersion: 21),
              let frames21 = NiuBLECompatOverlay21.frames(hour: 14, minute: 7) else {
            preconditionFailure("v21 compatibility timing fixture")
        }
        let plaintext = NiuBLEPlayCompatSchedule.overlayPlaintext(hour: 14, minute: 7)!
        let chunks = (0..<4).map { index in
            Data(plaintext[(index * 16)..<(index * 16 + 16)])
        }
        check(frames21.count == 4 && frames21.allSatisfy { frame in
            guard frame.count == 23, frame[0] == 0x5A, frame[1] == 0xA5,
                  frame[4] == 0x02, frame.last == 0x96 else { return false }
            let declared = (Int(frame[2]) << 8) | Int(frame[3])
            guard declared == frame.count - 4 else { return false }
            let sum = frame.prefix(frame.count - 2).reduce(UInt8(0), &+)
            guard sum == frame[frame.count - 2] else { return false }
            return true
        }, "v21 overlay cleanup frames use ordinary 0x02 big-frame format")
        for (index, frame) in frames21.enumerated() {
            let payload = Data(frame[5..<(frame.count - 2)].map { $0 &- 0x33 })
            check(payload == chunks[index], "v21 overlay frame \(index) reuses Play cleanup block data")
        }

        func runTiming(_ timing: NiuBLECompatibilityTiming)
            -> (times: [(TimeInterval, Data)], outcome: NiuBLEPlayCompatOutcome?) {
            var virtualNow: TimeInterval = 0
            var sent: [(TimeInterval, Data)] = []
            var outcome: NiuBLEPlayCompatOutcome?
            let codec = NiuBLEPlayCompatCodec(
                isReady: { true },
                protectedFrame: { header, plaintext in
                    var data = Data(header); data.append(plaintext); data.append(0); return data
                },
                startFrame: { _, _ in Data(repeating: 0x0D, count: 17) },
                infoFrame: { _, _, _ in Data(repeating: 0x0E, count: 23) },
                chunkFrame: { index, _ in Data([0x5A, UInt8(truncatingIfNeeded: index)]) },
                rejectionReason: { _ in nil },
                chunkAcknowledgement: { _, _, _ in nil }
            )
            let session = NiuBLEPlayCompatSession(
                codec: codec,
                sendFrame: { frame, completion in
                    sent.append((virtualNow, frame))
                    completion(.success(()))
                },
                clock: { virtualNow },
                unixNow: { 1_700_000_000 },
                localHourMinute: { (14, 7) },
                schedule: { _, _ in return {} },
                log: { _ in }
            )
            let chunkFrames = [
                Data([0x5A, 0x01]) + Data(repeating: 0x21, count: 19),
                Data([0x5A, 0x02]) + Data(repeating: 0x22, count: 19),
            ]
            let plan = NiuBLEPlayCompatPlan(
                byteCount: 1000, chunkCount: 2, payloadBudget: 494, ackGroupSize: 30,
                startFrame: Data(repeating: 0x0D, count: 17),
                infoFrame: Data(repeating: 0x0E, count: 23),
                chunkFrames: chunkFrames, userIntervalMilliseconds: 300,
                persistent: false, timing: timing, overlayFramesProvider: nil)
            try! session.submit(plan: plan) { outcome = $0 }
            while virtualNow <= 12 && outcome == nil {
                session.pump()
                if outcome == nil { virtualNow += 0.001 }
            }
            return (sent, outcome)
        }
        let generic21 = runTiming(timing21)
        let start21 = generic21.times.first
        let info21 = generic21.times.first { $0.1.first == 0x0E }
        let chunks21 = generic21.times.filter { $0.1.first == 0x5A }
        check(generic21.outcome?.completed == true && generic21.outcome?.businessConfirmed == false &&
                generic21.outcome?.ackGroups == 0 && generic21.outcome?.writtenChunks == 2,
              "v21 compatibility completes writes without fabricating business confirmation")
        check(start21 != nil && abs(start21!.0 - 1.0) < 0.004 &&
                info21 != nil && abs((info21!.0 - start21!.0) - 0.160) < 0.004 &&
                chunks21.count == 2 &&
                abs((chunks21[0].0 - start21!.0) - 0.260) < 0.004 &&
                abs((chunks21[1].0 - chunks21[0].0) - 0.018) < 0.004,
              "v21 compatibility uses 1000/160/260/18ms defaults without Play init")
        check(!generic21.times.contains { $0.1.count == 20 },
              "v21 compatibility emits no legacy Play init/overlay frames")

        let defaults20 = NiuBLETransportProfile(protocolVersion: 20)
        let timing20Generic = NiuBLECompatibilityTiming.make(profile: defaults20,
                                                             model: .wind,
                                                             liveProtocolVersion: 20)!
        // Reuse the same session fixture with 20-byte frames where the timing is generic 20.
        var virtualNow: TimeInterval = 0
        var sent20: [(TimeInterval, Data)] = []
        var outcome20: NiuBLEPlayCompatOutcome?
        let codec20 = NiuBLEPlayCompatCodec(
            isReady: { true }, protectedFrame: { _, _ in nil },
            startFrame: { _, _ in nil }, infoFrame: { _, _, _ in nil }, chunkFrame: { _, _ in nil },
            rejectionReason: { _ in nil }, chunkAcknowledgement: { _, _, _ in nil })
        let session20 = NiuBLEPlayCompatSession(
            codec: codec20,
            sendFrame: { frame, completion in sent20.append((virtualNow, frame)); completion(.success(())) },
            clock: { virtualNow }, unixNow: { 1_700_000_000 },
            localHourMinute: { (14, 7) }, schedule: { _, _ in return {} }, log: { _ in })
        let start20Frame = Data(repeating: 0x0D, count: 20)
        let info20Frame = Data(repeating: 0x0E, count: 20)
        let chunks20 = [Data(repeating: 0x04, count: 20), Data(repeating: 0x05, count: 20)]
        let plan20 = NiuBLEPlayCompatPlan(byteCount: 1000, chunkCount: 2, payloadBudget: 501,
                                          ackGroupSize: 30, startFrame: start20Frame,
                                          infoFrame: info20Frame, chunkFrames: chunks20,
                                          userIntervalMilliseconds: 300, persistent: false,
                                          timing: timing20Generic, overlayFramesProvider: nil)
        try! session20.submit(plan: plan20) { outcome20 = $0 }
        while virtualNow <= 5 && outcome20 == nil {
            session20.pump()
            if outcome20 == nil { virtualNow += 0.001 }
        }
        let start20 = sent20.first { $0.1 == start20Frame }
        let info20 = sent20.first { $0.1 == info20Frame }
        let chunks20Sent = sent20.filter { $0.1 == chunks20[0] || $0.1 == chunks20[1] }
        check(outcome20?.completed == true && sent20.count == 4 &&
                start20 != nil && abs(start20!.0 - 1.300) < 0.004 &&
                info20 != nil && abs((info20!.0 - start20!.0) - 0.150) < 0.004 &&
                chunks20Sent.count == 2 &&
                abs((chunks20Sent[0].0 - start20!.0) - 0.240) < 0.004 &&
                abs((chunks20Sent[1].0 - chunks20Sent[0].0) - 0.016) < 0.004,
              "generic v20 compatibility uses 1300/150/240/16ms and no Play init/overlay")

        var overlayClock: TimeInterval = 0
        var overlayAllowed = false
        var overlaySent: [Data] = []
        var overlayOutcome: NiuBLEPlayCompatOutcome?
        let overlayCodec = NiuBLEPlayCompatCodec(
            isReady: { true },
            protectedFrame: { _, _ in nil },
            startFrame: { _, _ in nil }, infoFrame: { _, _, _ in nil }, chunkFrame: { _, _ in nil },
            rejectionReason: { _ in nil }, chunkAcknowledgement: { _, _, _ in nil },
            overlayAllowed: { overlayAllowed })
        let overlaySession = NiuBLEPlayCompatSession(
            codec: overlayCodec,
            sendFrame: { frame, completion in
                overlaySent.append(frame)
                completion(.success(()))
            },
            clock: { overlayClock }, unixNow: { 1_700_000_000 },
            localHourMinute: { (14, 7) }, schedule: { _, _ in return {} }, log: { _ in })
        let overlayPlan = NiuBLEPlayCompatPlan(
            byteCount: 1000, chunkCount: 2, payloadBudget: 494, ackGroupSize: 30,
            startFrame: Data(repeating: 0x0D, count: 17),
            infoFrame: Data(repeating: 0x0E, count: 23),
            chunkFrames: [
                Data([0x5A, 0x01]) + Data(repeating: 0x21, count: 19),
                Data([0x5A, 0x02]) + Data(repeating: 0x22, count: 19),
            ],
            userIntervalMilliseconds: 300, persistent: true, timing: timing21Overlay,
            overlayFramesProvider: { hour, minute in
                NiuBLECompatOverlay21.frames(hour: hour, minute: minute)
            })
        try! overlaySession.submit(plan: overlayPlan) { overlayOutcome = $0 }
        while overlayClock <= 2 && overlayOutcome == nil {
            overlaySession.pump()
            if overlayOutcome == nil { overlayClock += 0.001 }
        }
        check(overlayOutcome?.completed == true,
              "persistent v21 compatibility photo completes before overlay tick")
        overlayClock = 2.0
        overlaySession.pump()
        check(overlaySent.filter { $0.first == 0x5A && $0.count == 23 }.isEmpty,
              "v21 overlay cleanup is not sent before confirmed navigation entry")
        overlayAllowed = true
        overlayClock = 6.0
        overlaySession.pump()
        let overlayFrames = overlaySent.filter { $0.first == 0x5A && $0.count == 23 }
        check(overlayFrames.count == 4 && overlayFrames == frames21,
              "confirmed v21 compatibility actually emits the four overlay cleanup fields")
        overlaySession.endTimeline()
        check(!overlaySession.hasPendingWork,
              "overlay cleanup timeline clears timers on end")
    }

    static func v21StandardWriteChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        let channel = MockMixedChannel()
        channel.protocolVersion = 21
        channel.mtu = 512
        channel.maximumWriteLength = 509
        channel.supportsWriteWithoutResponse = true
        channel.maximumWriteLengthWithoutResponse = 512
        channel.autoComplete = false
        channel.encode = { message in
            switch message {
            case .dataChunk(_, let payload):
                return Data(repeating: 0x5A, count: payload.count + 15)
            default:
                return Data(repeating: 0xBB, count: 17)
            }
        }
        let transport = NiuBLEProjectionNavigationTransport(channel: channel, timeout: 5, now: { 0 })
        let payload = Data(repeating: 0x11, count: 10)
        try! transport.sendDataChunk(.dataChunk(index: 0, payload: payload),
                                     isGroupEnd: false, retransmit: false, tailCompletion: nil)
        check(channel.writes.count == 1 && channel.writes[0].mode == .unacknowledged,
              "v21 standard interior chunk prefers unacknowledged write when supported")
        channel.finishNext(.success(()))
        try! transport.sendDataChunk(.dataChunk(index: 1, payload: payload),
                                     isGroupEnd: true, retransmit: false, tailCompletion: nil)
        check(channel.writes.count == 2 && channel.writes[1].mode == .acknowledged,
              "v21 standard group tail stays acknowledged")
        channel.finishNext(.success(()))
        try! transport.sendDataChunk(.dataChunk(index: 0, payload: payload),
                                     isGroupEnd: false, retransmit: true, tailCompletion: nil)
        check(channel.writes.count == 3 && channel.writes[2].mode == .acknowledged,
              "v21 standard retransmit stays acknowledged")
        channel.finishNext(.success(()))
        channel.supportsWriteWithoutResponse = false
        channel.maximumWriteLengthWithoutResponse = 0
        try! transport.sendDataChunk(.dataChunk(index: 2, payload: payload),
                                     isGroupEnd: false, retransmit: false, tailCompletion: nil)
        check(channel.writes.count == 4 && channel.writes[3].mode == .acknowledged,
              "v21 standard falls back to acknowledged writes when capability is missing")
        channel.finishNext(.success(()))
        transport.invalidate()
    }

    static func v21NavigationLifecycleChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        func acceptedEntryReply() -> Data {
            var frame: [UInt8] = [0x5A, 0xA5, 0x00, 0x04, 0x82, 0x00 &+ 0x33]
            let sum = frame.reduce(UInt8(0), &+)
            frame.append(sum)
            frame.append(0x96)
            return Data(frame)
        }
        func rejectedEntryReply(status: UInt8 = 1) -> Data {
            var frame: [UInt8] = [0x5A, 0xA5, 0x00, 0x04, 0x82, status &+ 0x33]
            let sum = frame.reduce(UInt8(0), &+)
            frame.append(sum)
            frame.append(0x96)
            return Data(frame)
        }
        let peer = UUID()
        let context = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                                                      connectionGeneration: 31,
                                                      protocolVersion: 21)
        guard let wind = NiuWindPhotoChannel(context: context, mtu: 512, key: "", canBus: true) else {
            preconditionFailure("real v21 wind for lifecycle")
        }
        let provider = NiuBLEAuthorizedNavigationModuleProvider(context: context, module: wind)
        var writes: [Data] = []
        wind.writePreparation = { frame, done in
            writes.append(frame)
            done(true)
        }
        var clock: TimeInterval = 0
        wind.v21Clock = { clock }
        check(provider.pollPhotoPreparation() == nil && writes.isEmpty &&
                !provider.isPreparingPhoto && !provider.isV21PhotoNavigationEntryConfirmed,
              "v21 auto navigation entry/exit is disabled by default")
        provider.requestPhotoNavigationExit()
        check(writes.isEmpty, "disabled lifecycle never writes an exit frame")
        provider.setV21NavigationAutoEnabled(true)
        check(provider.pollPhotoPreparation() != nil && provider.isPreparingPhoto &&
                writes.count == 1 &&
                writes[0] == NiuBLEPhotoNavigationEntryFrame.frame(canBus: true, action: .start),
              "enabled v21 lifecycle sends one CAN entry frame and waits for reply")
        clock = 1.499
        check(provider.pollPhotoPreparation() != nil && writes.count == 1,
              "entry waits without retry before 1500ms")
        clock = 1.501
        check(provider.pollPhotoPreparation() == nil && !provider.isPreparingPhoto &&
                writes.count == 1 && provider.photoNavigationHint?.contains("未收到仪表回执") == true &&
                !provider.isV21PhotoNavigationEntryConfirmed,
              "unconfirmed entry falls back to manual hint after 1500ms without retry")
        provider.requestPhotoNavigationExit()
        check(writes.count == 1, "unconfirmed entry never allows an exit write")

        guard let acceptedWind = NiuWindPhotoChannel(context: context, mtu: 512, key: "",
                                                     canBus: false) else {
            preconditionFailure("real v21 wind for accepted entry")
        }
        let acceptedProvider = NiuBLEAuthorizedNavigationModuleProvider(context: context,
                                                                        module: acceptedWind)
        var acceptedWrites: [Data] = []
        acceptedWind.writePreparation = { frame, done in
            acceptedWrites.append(frame)
            done(true)
        }
        var acceptedClock: TimeInterval = 10
        acceptedWind.v21Clock = { acceptedClock }
        acceptedProvider.setV21NavigationAutoEnabled(true)
        check(acceptedProvider.pollPhotoPreparation() != nil && acceptedWrites.count == 1 &&
                acceptedWrites[0] == NiuBLEPhotoNavigationEntryFrame.frame(canBus: false, action: .start),
              "v21 lifecycle uses the ordinary-bus entry field")
        acceptedProvider.receiveNavigationNotification(acceptedEntryReply())
        check(acceptedProvider.isV21PhotoNavigationEntryConfirmed &&
                acceptedProvider.pollPhotoPreparation() == nil && acceptedWrites.count == 1,
              "matching start reply confirms this-session entry without another write")
        acceptedProvider.requestPhotoNavigationExit()
        check(acceptedWrites.count == 2 &&
                acceptedWrites[1] == NiuBLEPhotoNavigationEntryFrame.frame(canBus: false, action: .stop),
              "confirmed entry allows exactly one exit frame on explicit stop")
        acceptedProvider.receiveNavigationNotification(acceptedEntryReply())
        acceptedClock += 2
        check(acceptedWrites.count == 2 && !acceptedProvider.isV21PhotoNavigationEntryConfirmed,
              "exit writes at most once and late replies cannot revive entry")
        acceptedProvider.cancelPhotoPreparation()
        check(acceptedWrites.count == 2, "cancel sends no further lifecycle write")

        guard let unknownWind = NiuWindPhotoChannel(context: context, mtu: 512, key: "", canBus: nil) else {
            preconditionFailure("real v21 wind for unknown bus")
        }
        let unknownProvider = NiuBLEAuthorizedNavigationModuleProvider(context: context,
                                                                       module: unknownWind)
        var unknownWrites = 0
        unknownWind.writePreparation = { _, done in unknownWrites += 1; done(true) }
        unknownProvider.setV21NavigationAutoEnabled(true)
        check(unknownProvider.pollPhotoPreparation() == nil && unknownWrites == 0 &&
                unknownProvider.photoNavigationHint?.contains("总线") == true,
              "unknown bus skips entry writes and prompts manual entry")

        guard let rejectedWind = NiuWindPhotoChannel(context: context, mtu: 512, key: "", canBus: true) else {
            preconditionFailure("real v21 wind for rejected entry")
        }
        let rejectedProvider = NiuBLEAuthorizedNavigationModuleProvider(context: context,
                                                                        module: rejectedWind)
        var rejectedWrites: [Data] = []
        rejectedWind.writePreparation = { frame, done in rejectedWrites.append(frame); done(true) }
        rejectedProvider.setV21NavigationAutoEnabled(true)
        _ = rejectedProvider.pollPhotoPreparation()
        rejectedProvider.receiveNavigationNotification(rejectedEntryReply())
        check(rejectedProvider.pollPhotoPreparation() != nil && rejectedWrites.count == 1 &&
                !rejectedProvider.isV21PhotoNavigationEntryConfirmed,
              "explicit entry rejection stops preparation without retry")
        rejectedProvider.requestPhotoNavigationExit()
        check(rejectedWrites.count == 1, "rejected entry never allows an exit write")
    }

    static func autoSwitchAndKeepAlivePolicyChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        let completeEvidence = NiuBLEReceiptTimeoutEvidence(timedOut: true,
                                                            startWriteCompleted: true,
                                                            infoWriteCompleted: true,
                                                            tailWriteCompleted: true)
        let timeoutError = NiuBLEProjectionError.acknowledgementTimeout(attempts: 1)
        func decide(single: Bool = false, manualStop: Bool = false, continuous: Bool = true,
                    requested: NiuBLETransportStrategy = .automatic, current: NiuBLETransportStrategy = .standard,
                    protocolVersion: Int = 21, enabled: Bool = true, already: Bool = false,
                    unchanged: Bool = true, authorized: Bool = true,
                    error: NiuBLEProjectionError? = timeoutError,
                    evidence: NiuBLEReceiptTimeoutEvidence? = completeEvidence,
                    compatibleFailure: Bool = false) -> NiuBLEAutoSwitchDecision {
            NiuBLEAutoSwitchPolicy.decide(requestedStrategy: requested,
                                          switchEnabled: enabled,
                                          liveProtocolVersion: protocolVersion,
                                          currentStrategy: current,
                                          continuousProjection: continuous,
                                          singleImageTest: single,
                                          authorizedAndConnected: authorized,
                                          manualStop: manualStop,
                                          protocolAndDeviceUnchanged: unchanged,
                                          alreadySwitchedThisStart: already,
                                          error: error,
                                          evidence: evidence,
                                          compatibleTransportFailure: compatibleFailure)
        }
        let eligibleStandard = decide()
        check(eligibleStandard.shouldSwitch && eligibleStandard.targetStrategy == .compatible,
              "eligible standard receipt timeout may switch once to compatible")
        check(!decide(single: true).shouldSwitch, "single image test never switches")
        check(!decide(manualStop: true).shouldSwitch, "manual stop never switches")
        check(!decide(continuous: false).shouldSwitch, "non-continuous transfer never switches")
        check(!decide(requested: .standard).shouldSwitch, "manual standard never auto switches")
        check(!decide(current: .compatible).shouldSwitch, "already compatible never switches")
        check(!decide(protocolVersion: 10).shouldSwitch, "protocol 10 never switches")
        check(!decide(enabled: false).shouldSwitch, "disabled switch never switches")
        check(!decide(already: true).shouldSwitch, "at most one switch per start")
        check(!decide(unchanged: false).shouldSwitch, "device/protocol change blocks switch")
        check(!decide(authorized: false).shouldSwitch, "lost authorization blocks switch")
        check(!decide(error: NiuBLEProjectionError.transportFailure).shouldSwitch,
              "system write failure never switches")
        check(!decide(error: nil).shouldSwitch, "missing timeout never switches")
        check(!decide(evidence: nil).shouldSwitch, "missing structured evidence never switches")
        let notStart = NiuBLEReceiptTimeoutEvidence(timedOut: true, startWriteCompleted: false,
                                                    infoWriteCompleted: true, tailWriteCompleted: true)
        let notInfo = NiuBLEReceiptTimeoutEvidence(timedOut: true, startWriteCompleted: true,
                                                   infoWriteCompleted: false, tailWriteCompleted: true)
        let notTail = NiuBLEReceiptTimeoutEvidence(timedOut: true, startWriteCompleted: true,
                                                   infoWriteCompleted: true, tailWriteCompleted: false)
        check(!decide(evidence: notStart).shouldSwitch &&
                !decide(evidence: notInfo).shouldSwitch &&
                !decide(evidence: notTail).shouldSwitch,
              "all start/info/tail system write successes are required")
        let retransmitEvidence = NiuBLEReceiptTimeoutEvidence(
            timedOut: true, startWriteCompleted: true, infoWriteCompleted: true,
            tailWriteCompleted: true, retransmitObserved: true)
        check(!decide(evidence: retransmitEvidence).shouldSwitch &&
                !retransmitEvidence.isEligibleTimeout,
              "missing-chunk retransmit/timeout never auto-switches")
        check(completeEvidence.isEligibleTimeout && !notTail.isEligibleTimeout &&
                !NiuBLEReceiptTimeoutEvidence(timedOut: false, startWriteCompleted: true,
                                              infoWriteCompleted: true, tailWriteCompleted: true).isEligibleTimeout,
              "receipt evidence distinguishes timeout and incomplete writes")

        let compatibleFailure = decide(current: .compatible,
                                       error: NiuBLEProjectionError.transportFailure,
                                       evidence: nil,
                                       compatibleFailure: true)
        check(compatibleFailure.shouldSwitch && compatibleFailure.targetStrategy == .standard,
              "reliable compatible write failure or explicit rejection may switch once to standard")
        let compatibleRejected = decide(current: .compatible,
                                        error: NiuBLEProjectionError.transportFailure,
                                        evidence: nil,
                                        compatibleFailure: true)
        check(compatibleRejected.targetStrategy == .standard,
              "compatible explicit rejection retries standard once")
        check(!decide(current: .compatible,
                      error: NiuBLEProjectionError.transportFailure,
                      evidence: nil).shouldSwitch,
              "compatible without a reliable failure never switches")
        check(!decide(current: .compatible,
                      error: nil,
                      evidence: nil,
                      compatibleFailure: true).shouldSwitch,
              "compatible missing error never switches")
        check(!decide(single: true, current: .compatible,
                      error: NiuBLEProjectionError.transportFailure,
                      evidence: nil,
                      compatibleFailure: true).shouldSwitch &&
                !decide(manualStop: true, current: .compatible,
                        error: NiuBLEProjectionError.transportFailure,
                        evidence: nil,
                        compatibleFailure: true).shouldSwitch &&
                !decide(continuous: false, current: .compatible,
                        error: NiuBLEProjectionError.transportFailure,
                        evidence: nil,
                        compatibleFailure: true).shouldSwitch &&
                !decide(requested: .standard, current: .compatible,
                        error: NiuBLEProjectionError.transportFailure,
                        evidence: nil,
                        compatibleFailure: true).shouldSwitch &&
                !decide(current: .compatible,
                        enabled: false,
                        error: NiuBLEProjectionError.transportFailure,
                        evidence: nil,
                        compatibleFailure: true).shouldSwitch &&
                !decide(current: .compatible,
                        already: true,
                        error: NiuBLEProjectionError.transportFailure,
                        evidence: nil,
                        compatibleFailure: true).shouldSwitch &&
                !decide(current: .compatible,
                        unchanged: false,
                        error: NiuBLEProjectionError.transportFailure,
                        evidence: nil,
                        compatibleFailure: true).shouldSwitch &&
                !decide(current: .compatible,
                        authorized: false,
                        error: NiuBLEProjectionError.transportFailure,
                        evidence: nil,
                        compatibleFailure: true).shouldSwitch,
              "compatible fallback keeps all safety gates and the one-switch limit")
        check(!decide(current: .compatible,
                      error: NiuBLEProjectionError.disconnected,
                      evidence: nil,
                      compatibleFailure: true).shouldSwitch &&
                !decide(current: .compatible,
                        error: NiuBLEProjectionError.notConnected,
                        evidence: nil,
                        compatibleFailure: true).shouldSwitch,
              "disconnect or authorization loss blocks compatible fallback")

        // Version confirmation policy matrix.
        let fxtBuiltin = NiuBLEVersionSwitchPolicy.mismatch(
            model: .fxtSport, custom: nil, measuredVersion: 21,
            isCurrentVehicleSession: true)
        let nxtBuiltin = NiuBLEVersionSwitchPolicy.mismatch(
            model: .nxtSport, custom: nil, measuredVersion: 20,
            isCurrentVehicleSession: true)
        let windSelected20Measured21 = NiuBLEVersionSwitchPolicy.mismatch(
            model: .wind, custom: nil, measuredVersion: 21,
            isCurrentVehicleSession: true)
        let mtSelected21Measured20 = NiuBLEVersionSwitchPolicy.mismatch(
            model: .mtSport2026, custom: nil, measuredVersion: 20,
            isCurrentVehicleSession: true)
        let marathonMeasured20 = NiuBLEVersionSwitchPolicy.mismatch(
            model: .nxMarathon2026, custom: nil, measuredVersion: 20,
            isCurrentVehicleSession: true)
        let marathonMeasured21 = NiuBLEVersionSwitchPolicy.mismatch(
            model: .nxMarathon2026, custom: nil, measuredVersion: 21,
            isCurrentVehicleSession: true)
        let cachedOrOtherVehicle = NiuBLEVersionSwitchPolicy.mismatch(
            model: .wind, custom: nil, measuredVersion: 21,
            isCurrentVehicleSession: false)
        let cloudProtocol = NiuBLEVersionSwitchPolicy.mismatch(
            model: .wind, custom: nil, measuredVersion: nil,
            isCurrentVehicleSession: true)
        let custom20Measured21 = NiuBLEVersionSwitchPolicy.mismatch(
            model: .wind,
            custom: NiuBLECustomPreset(baseModel: .wind, protocolVersion: 20),
            measuredVersion: 21,
            isCurrentVehicleSession: true)
        let custom21Measured20 = NiuBLEVersionSwitchPolicy.mismatch(
            model: .fxtSport,
            custom: NiuBLECustomPreset(baseModel: .fxtSport, protocolVersion: 21),
            measuredVersion: 20,
            isCurrentVehicleSession: true)
        check(fxtBuiltin == nil && nxtBuiltin == nil,
              "dual-version built-in Sport models follow the measured version without prompting")
        check(windSelected20Measured21?.selectedVersion == 20 &&
                windSelected20Measured21?.measuredVersion == 21 &&
                !(windSelected20Measured21?.isCustomPreset ?? true) &&
                mtSelected21Measured20?.selectedVersion == 21 &&
                mtSelected21Measured20?.measuredVersion == 20,
              "single-version built-in mismatch prompts in both 20/21 directions")
        check(marathonMeasured21 == nil &&
                marathonMeasured20?.selectedVersion == 21 &&
                marathonMeasured20?.measuredVersion == 20,
              "NX Marathon 2026 defaults to Bluetooth 21 and prompts on cross-version match")
        check(cachedOrOtherVehicle == nil && cloudProtocol == nil,
              "cached, cloud or another vehicle protocol never triggers confirmation")
        check(custom20Measured21?.selectedVersion == 20 &&
                custom20Measured21?.isCustomPreset == true &&
                custom21Measured20?.selectedVersion == 21 &&
                custom21Measured20?.isCustomPreset == true,
              "explicit custom preset version mismatch prompts in both directions")
        check(NiuBLEVersionSwitchPolicy.confirmationMessage(selectedVersion: 20, measuredVersion: 21)
                .contains("蓝牙 20") &&
                NiuBLEVersionSwitchPolicy.confirmationMessage(selectedVersion: 20, measuredVersion: 21)
                .contains("蓝牙 21") &&
                NiuBLEVersionSwitchPolicy.targetTitle(measuredVersion: 21) == "蓝牙 21 · 自动" &&
                NiuBLEVersionSwitchPolicy.confirmButtonTitle(measuredVersion: 21).contains("蓝牙 21 · 自动") &&
                !NiuBLEVersionSwitchPolicy.rejectButtonTitle.isEmpty,
              "version confirmation copy states selected/measured versions and Bluetooth X · Auto")
        let suiteConfirm = "CarWithin.NiuBLEVersionSwitchSmoke." + UUID().uuidString
        guard let confirmDefaults = UserDefaults(suiteName: suiteConfirm) else {
            preconditionFailure("isolated BLE version confirmation defaults")
        }
        defer { confirmDefaults.removePersistentDomain(forName: suiteConfirm) }
        guard let builtInBefore = NiuBLECustomPreset(baseModel: .fxtSport, protocolVersion: 20,
                                                     strategy20: .standard, strategy21: .compatible) else {
            preconditionFailure("version confirmation fixture")
        }
        NiuBLECustomPresetStore.upsert(builtInBefore, defaults: confirmDefaults)
        NiuBLECustomPresetStore.selectCustom(for: .fxtSport, defaults: confirmDefaults)
        let adopted = NiuBLECustomPresetStore.adoptMeasuredProtocolVersion(
            21, for: .fxtSport, defaults: confirmDefaults)
        let adoptedRecord = NiuBLECustomPresetStore.active(for: .fxtSport, defaults: confirmDefaults)
        check(adopted?.baseModelRaw == NiuPhotoModel.fxtSport.rawValue &&
                adoptedRecord?.protocolVersion == 21 &&
                adoptedRecord?.strategy(for: 21) == .automatic &&
                adoptedRecord?.strategy(for: 20) == .standard &&
                NiuBLECustomPresetStore.load(defaults: confirmDefaults).count == 1,
              "confirmed switch keeps the base built-in model and sets measured version automatic")
        let freshAdopt = NiuBLECustomPresetStore.adoptMeasuredProtocolVersion(
            21, for: .wind, defaults: confirmDefaults)
        check(freshAdopt?.baseModelRaw == NiuPhotoModel.wind.rawValue &&
                freshAdopt?.protocolVersion == 21 &&
                freshAdopt?.strategy(for: 21) == .automatic &&
                NiuBLECustomPresetStore.active(for: .wind, defaults: confirmDefaults)?.protocolVersion == 21 &&
                NiuBLECustomPresetStore.load(defaults: confirmDefaults).count == 2,
              "built-in mismatch confirmation creates the existing-style custom preset at measured version automatic")
        check(NiuBLECustomPresetStore.adoptMeasuredProtocolVersion(
            10, for: .wind, defaults: confirmDefaults) == nil,
              "invalid measured protocol is never written")
        let selectionMismatch = NiuBLEVersionSwitchPolicy.mismatch(
            model: .wind, custom: nil, measuredVersion: 21, isCurrentVehicleSession: true)
        let selectionCustom = NiuBLECustomPreset(baseModel: .wind, protocolVersion: 20)
        let selectionCustomMismatch = NiuBLEVersionSwitchPolicy.mismatch(
            model: .wind, custom: selectionCustom, measuredVersion: 21, isCurrentVehicleSession: true)
        check(selectionMismatch != nil &&
                NiuBLEVersionSwitchPolicy.selectionStillMatches(
                    expectedMismatch: selectionMismatch!, expectedCustom: nil,
                    currentModel: .wind, currentCustom: nil, currentMeasuredVersion: 21) &&
                !NiuBLEVersionSwitchPolicy.selectionStillMatches(
                    expectedMismatch: selectionMismatch!, expectedCustom: nil,
                    currentModel: .mtSport2026, currentCustom: nil, currentMeasuredVersion: 21) &&
                !NiuBLEVersionSwitchPolicy.selectionStillMatches(
                    expectedMismatch: selectionMismatch!, expectedCustom: nil,
                    currentModel: .wind, currentCustom: nil, currentMeasuredVersion: 20) &&
                !NiuBLEVersionSwitchPolicy.selectionStillMatches(
                    expectedMismatch: selectionMismatch!, expectedCustom: nil,
                    currentModel: .wind, currentCustom: nil, currentMeasuredVersion: nil) &&
                selectionCustomMismatch != nil &&
                NiuBLEVersionSwitchPolicy.selectionStillMatches(
                    expectedMismatch: selectionCustomMismatch!, expectedCustom: selectionCustom,
                    currentModel: .wind, currentCustom: selectionCustom, currentMeasuredVersion: 21) &&
                !NiuBLEVersionSwitchPolicy.selectionStillMatches(
                    expectedMismatch: selectionCustomMismatch!, expectedCustom: selectionCustom,
                    currentModel: .wind,
                    currentCustom: NiuBLECustomPreset(baseModel: .wind, protocolVersion: 21),
                    currentMeasuredVersion: 21),
              "selection confirmation revalidates live version and unchanged model/custom selection")
        check(NiuQuickSetupReusePolicy.requiresExplicitReplacement(
                existingRecord: NiuBLECustomPreset(baseModel: .wind, protocolVersion: 20,
                                                   strategy20: .automatic),
                selectedExplicitVersion: 20,
                measuredVersion: 21) &&
                NiuQuickSetupReusePolicy.requiresExplicitReplacement(
                    existingRecord: nil,
                    selectedExplicitVersion: 20,
                    measuredVersion: 21) &&
                !NiuQuickSetupReusePolicy.requiresExplicitReplacement(
                    existingRecord: nil,
                    selectedExplicitVersion: nil,
                    measuredVersion: 21) &&
                !NiuQuickSetupReusePolicy.requiresExplicitReplacement(
                    existingRecord: NiuBLECustomPreset(baseModel: .wind, protocolVersion: 21,
                                                       strategy21: .automatic),
                    selectedExplicitVersion: 21,
                    measuredVersion: 21),
              "quick setup confirms replacing another version or explicit selected version only")

        check(NiuBLEStaticKeepAlivePolicy.shouldRepeat(enabled: true, continuousProjection: true,
                                                       singleImageTest: false, liveAuthorized: true,
                                                       connectionReady: true, sourceFrameAvailable: true,
                                                       hasRecentValidFrame: true, staticFrame: true,
                                                       intervalElapsed: true),
              "static keepalive repeats only with live frame and authorization")
        check(!NiuBLEStaticKeepAlivePolicy.shouldRepeat(enabled: false, continuousProjection: true,
                                                        singleImageTest: false, liveAuthorized: true,
                                                        connectionReady: true, sourceFrameAvailable: true,
                                                        hasRecentValidFrame: true, staticFrame: true,
                                                        intervalElapsed: true),
              "static keepalive defaults off")
        for mutate in 0..<7 {
            let enabled = mutate != 0
            let continuous = mutate != 1
            let single = mutate == 2
            let authorized = mutate != 3
            let connection = mutate != 4
            let source = mutate != 5
            let recent = mutate != 6
            check(!NiuBLEStaticKeepAlivePolicy.shouldRepeat(enabled: enabled,
                                                            continuousProjection: continuous,
                                                            singleImageTest: single,
                                                            liveAuthorized: authorized,
                                                            connectionReady: connection,
                                                            sourceFrameAvailable: source,
                                                            hasRecentValidFrame: recent,
                                                            staticFrame: true,
                                                            intervalElapsed: true),
                  "static keepalive guard \(mutate) blocks when a live requirement fails")
        }
        check(!NiuBLEStaticKeepAlivePolicy.shouldRepeat(enabled: true, continuousProjection: true,
                                                        singleImageTest: false, liveAuthorized: true,
                                                        connectionReady: true, sourceFrameAvailable: true,
                                                        hasRecentValidFrame: true, staticFrame: false,
                                                        intervalElapsed: true) &&
                !NiuBLEStaticKeepAlivePolicy.shouldRepeat(enabled: true, continuousProjection: true,
                                                          singleImageTest: false, liveAuthorized: true,
                                                          connectionReady: true, sourceFrameAvailable: true,
                                                          hasRecentValidFrame: true, staticFrame: true,
                                                          intervalElapsed: false),
              "static keepalive does not fire for moving frames or before interval")
    }

    static func v21ConfiguredTimeoutChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        let peer = UUID()
        let context = NiuLiveVehicleConnectionContext(peerIdentifier: peer,
                                                      connectionGeneration: 41,
                                                      protocolVersion: 21)
        guard let wind = NiuWindPhotoChannel(context: context, mtu: 512, key: "") else {
            preconditionFailure("v21 wind for configured timeout")
        }
        let provider = NiuBLEAuthorizedNavigationModuleProvider(context: context, module: wind)
        let channel = MockGatedNavigationChannel()
        channel.connectionGeneration = UInt32(context.connectionGeneration)
        channel.protocolVersion = 21
        channel.mtu = 512
        channel.maximumWriteLength = 509
        channel.navigationControlGate = provider
        channel.provider = provider
        var clock: TimeInterval = 0
        let transport = NiuBLEProjectionNavigationTransport(
            channel: channel, timeout: 2, now: { clock },
            slowPacingScheduler: { _, _ in return {} })
        var configuration = NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                          maximumFileBytes: 65535,
                                                          chunkGroupSize: 30,
                                                          acknowledgementTimeout: 0.2)
        configuration.usesExactAcknowledgementTimeout = true
        let sender = try! NiuBLEProjectionSender(transport: transport, configuration: configuration)
        try! sender.begin(fileData: Self.syntheticPayload(count: 1002),
                          width: 345, height: 255, speedKmh: nil, now: 0)
        func controlReply(_ subtype: Int) -> Data {
            var frame = Data([0x5A, 0xA5, 0x00, 0x05, 0x8D, 0x12, UInt8(subtype)])
            frame.append(frame.reduce(UInt8(0), &+))
            frame.append(0x96)
            return frame
        }
        provider.receiveNavigationNotification(controlReply(1))
        provider.receiveNavigationNotification(controlReply(2))
        clock = 0.199
        _ = sender.tick(now: clock)
        check(sender.isActive, "exact v21 200ms timeout stays active before deadline")
        clock = 0.201
        _ = sender.tick(now: clock)
        check(sender.state == .failed(.acknowledgementTimeout(attempts: 1)),
              "configured business receipt timeout is honored below legacy 3s floor")
        check(sender.receiptTimeoutEvidence.timedOut &&
                sender.receiptTimeoutEvidence.isEligibleTimeout &&
                !sender.receiptTimeoutEvidence.retransmitObserved,
              "exact timeout still carries clean initial write evidence")
    }

    static func blePresetAndWheelChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        check(NiuPhotoModel.play.defaultBLEProtocolVersion() == 20 &&
              NiuPhotoModel.nxWindPlus.defaultBLEProtocolVersion() == 20 &&
              NiuPhotoModel.fxWindPlus.defaultBLEProtocolVersion() == 20 &&
              NiuPhotoModel.nltCiti2025.defaultBLEProtocolVersion() == 20 &&
              NiuPhotoModel.nstSport2025.defaultBLEProtocolVersion() == 20 &&
              NiuPhotoModel.nstCiti2026.defaultBLEProtocolVersion() == 21 &&
              NiuPhotoModel.nlCiti2025.defaultBLEProtocolVersion() == 21 &&
              NiuPhotoModel.fsCiti2026.defaultBLEProtocolVersion() == 20 &&
              NiuPhotoModel.nxt2Citi2026.defaultBLEProtocolVersion() == 21 &&
              NiuPhotoModel.nxt2Sport2026.defaultBLEProtocolVersion() == 21 &&
              NiuPhotoModel.nxMarathon2026.defaultBLEProtocolVersion() == 21 &&
              NiuPhotoModel.mtSport2026.defaultBLEProtocolVersion() == 21,
              "model defaults map to BLE 20/21")
        check(NiuPhotoModel.fxtSport.defaultBLEProtocolVersion(observed: 20) == 20 &&
              NiuPhotoModel.nxtSport.defaultBLEProtocolVersion(observed: 21) == 21 &&
              NiuPhotoModel.fxtSport.defaultBLEProtocolVersion() == 20 &&
              NiuPhotoModel.nxtSport.defaultBLEProtocolVersion(observed: 10) == 20,
              "dual-protocol Sport models prefer same-device observation and fall back to 20")

        let suite = "CarWithin.NiuBLECustomPresetSmoke." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("isolated BLE custom defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let playFactory = NiuBLECustomPreset.factoryDefaults(for: .play)
        check(playFactory?.protocolVersion == 20 &&
              playFactory?.strategy(for: 20) == .automatic &&
              playFactory?.strategy(for: 21) == nil &&
              playFactory?.baseModel == .play,
              "Play factory custom uses Bluetooth 20 and automatic strategy")
        let marathonFactory = NiuBLECustomPreset.factoryDefaults(for: .nxMarathon2026)
        check(marathonFactory?.protocolVersion == 21 &&
              marathonFactory?.strategy(for: 21) == .automatic &&
              marathonFactory?.strategy(for: 20) == nil,
              "Marathon factory custom uses Bluetooth 21 and automatic strategy")
        check(NiuBLECustomPreset.factoryDefaults(for: .fxtSport)?.protocolVersion == 20 &&
              NiuBLECustomPreset.factoryDefaults(for: .nxt2Citi2026)?.protocolVersion == 21,
              "factory custom keeps model default generation")
        let replacedFactory = NiuBLECustomPresetStore.replaceWithFactoryDefaults(
            for: .nxt2Citi2026, defaults: defaults)
        check(replacedFactory == NiuBLECustomPreset.factoryDefaults(for: .nxt2Citi2026) &&
              NiuBLECustomPresetStore.active(for: .nxt2Citi2026, defaults: defaults) == replacedFactory &&
              NiuBLECustomPresetStore.load(defaults: defaults).count == 1,
              "factory custom creates one active record per model")
        _ = NiuBLECustomPresetStore.replaceWithFactoryDefaults(for: .nxt2Citi2026, defaults: defaults)
        check(NiuBLECustomPresetStore.load(defaults: defaults).count == 1,
              "factory replacement keeps one record per model")
        NiuBLECustomPresetStore.remove(for: .nxt2Citi2026, defaults: defaults)

        let photoSuite = "CarWithin.NiuBLEPhotoFactorySmoke." + UUID().uuidString
        if let photoDefaults = UserDefaults(suiteName: photoSuite) {
            defer { photoDefaults.removePersistentDomain(forName: photoSuite) }
            check(!NiuPhotoField.hasStoredOverrides(for: .play, defaults: photoDefaults),
                  "fresh photo settings have no overrides")
            photoDefaults.set(640, forKey: NiuPhotoField.key(for: .play, field: .width))
            photoDefaults.set(900, forKey: NiuPhotoField.key(for: .wind, field: .width))
            check(NiuPhotoField.hasStoredOverrides(for: .play, defaults: photoDefaults) &&
                  NiuPhotoField.hasStoredOverrides(for: .wind, defaults: photoDefaults),
                  "stored per-model overrides are detected")
            NiuPhotoField.reset(for: .play, defaults: photoDefaults)
            check(!NiuPhotoField.hasStoredOverrides(for: .play, defaults: photoDefaults) &&
                  NiuPhotoField.width.read(for: .play, defaults: photoDefaults) == NiuPhotoModel.play.initial(.width) &&
                  NiuPhotoField.width.read(for: .wind, defaults: photoDefaults) == 900,
                  "factory reset restores only the chosen model's shared photo defaults")
        } else { check(false, "local photo factory store") }

        let model = NiuPhotoModel.play
        check(NiuBLECustomPresetStore.active(for: model, defaults: defaults) == nil &&
              NiuBLECustomPresetStore.load(defaults: defaults).isEmpty,
              "reading the preset page/store never creates a custom")
        check(NiuBLECustomPresetStore.selectProtocolVersion(model.defaultBLEProtocolVersion(), for: model,
                                                             defaultVersion: 20, defaults: defaults) == nil &&
              NiuBLECustomPresetStore.load(defaults: defaults).isEmpty,
              "selecting the same default version creates no custom")
        check(NiuBLECustomPresetStore.selectStrategy(.automatic, protocolVersion: 20, for: model,
                                                      currentStrategy: .automatic, defaultVersion: 20,
                                                      defaults: defaults) == nil &&
              NiuBLECustomPresetStore.load(defaults: defaults).isEmpty,
              "selecting the displayed strategy creates no custom")

        let versionCustom = NiuBLECustomPresetStore.selectProtocolVersion(21, for: model,
                                                                            defaultVersion: 20, defaults: defaults)
        check(versionCustom?.protocolVersion == 21 && versionCustom?.baseModelRaw == model.rawValue &&
              versionCustom?.strategy(for: 20) == nil && versionCustom?.strategy(for: 21) == nil &&
              versionCustom?.displayName.contains("自定义") == true &&
              versionCustom?.displayName.contains(model.title) == true,
              "version edit creates a custom based on the base model")
        check(NiuBLECustomPresetStore.active(for: model, defaults: defaults)?.protocolVersion == 21 &&
              NiuBLECustomPresetStore.load(defaults: defaults).count == 1,
              "custom selection persists immediately")
        let persisted = NiuBLECustomPresetStore.active(for: model, defaults: defaults)
        check(persisted?.protocolVersion == 21 && persisted?.displayName.hasSuffix("自定义") == true,
              "custom survives a reload")

        let strategyCustom = NiuBLECustomPresetStore.selectStrategy(.standard, protocolVersion: 21,
                                                                     for: model, currentStrategy: .automatic,
                                                                     defaultVersion: 20, defaults: defaults)
        check(strategyCustom?.strategy(for: 21) == .standard &&
              strategyCustom?.protocolVersion == 21 &&
              NiuBLECustomPresetStore.load(defaults: defaults).count == 1,
              "strategy edit updates the same custom record")
        let noOp = NiuBLECustomPresetStore.selectStrategy(.standard, protocolVersion: 21, for: model,
                                                           currentStrategy: .standard, defaultVersion: 20,
                                                           defaults: defaults)
        check(noOp == nil &&
              NiuBLECustomPresetStore.load(defaults: defaults).count == 1 &&
              NiuBLECustomPresetStore.active(for: model, defaults: defaults)?.strategy(for: 21) == .standard,
              "no-op strategy edit does not create another custom")

        NiuBLECustomPresetStore.selectBuiltIn(defaults: defaults)
        check(NiuBLECustomPresetStore.active(for: model, defaults: defaults) == nil &&
              NiuBLECustomPresetStore.record(for: model, defaults: defaults)?.strategy(for: 21) == .standard,
              "reselecting the built-in model restores defaults and keeps custom reselectable")
        check(NiuBLECustomPresetStore.selectProtocolVersion(20, for: model, defaultVersion: 20,
                                                             defaults: defaults) == nil &&
              NiuBLECustomPresetStore.active(for: model, defaults: defaults) == nil,
              "built-in default version remains a no-op without creating a custom")
        let freshCustom = NiuBLECustomPresetStore.selectStrategy(.compatible, protocolVersion: 20, for: model,
                                                                 currentStrategy: .automatic, defaultVersion: 20,
                                                                 defaults: defaults)
        check(freshCustom?.protocolVersion == 20 && freshCustom?.strategy(for: 20) == .compatible &&
              freshCustom?.strategy(for: 21) == nil,
              "editing from built-in creates a fresh custom from model defaults")
        NiuBLECustomPresetStore.selectCustom(for: model, defaults: defaults)
        check(NiuBLECustomPresetStore.active(for: model, defaults: defaults)?.strategy(for: 20) == .compatible,
              "saved custom is reselectable without changing the base model")
        for other in NiuPhotoModel.allCases where other != model {
            check(NiuBLECustomPresetStore.active(for: other, defaults: defaults) == nil,
                  "custom selection is keyed to its base model")
        }
        NiuBLECustomPresetStore.remove(for: model, defaults: defaults)
        check(NiuBLECustomPresetStore.load(defaults: defaults).isEmpty &&
              NiuBLECustomPresetStore.active(for: model, defaults: defaults) == nil,
              "removing a custom clears only its record/selection")
        check(defaults.object(forKey: "niuVideo.customPresets.v1") == nil &&
              defaults.object(forKey: "niuVideo.selectedCustomPresetID") == nil,
              "BLE custom state never pollutes Wi-Fi custom preset storage")

        let removalSuite = "CarWithin.NiuBLECustomRemovalSmoke." + UUID().uuidString
        if let removalDefaults = UserDefaults(suiteName: removalSuite) {
            defer { removalDefaults.removePersistentDomain(forName: removalSuite) }
            let nxWind = NiuPhotoModel.wind
            let other = NiuPhotoModel.fxWind
            let activeCustom = NiuBLECustomPreset(baseModel: nxWind, protocolVersion: 21,
                                                  strategy21: .standard)
            let inactiveCustom = NiuBLECustomPreset(baseModel: other, protocolVersion: 20,
                                                    strategy20: .compatible)
            if let activeCustom, let inactiveCustom {
                NiuBLECustomPresetStore.upsert(activeCustom, defaults: removalDefaults)
                NiuBLECustomPresetStore.selectCustom(for: nxWind, defaults: removalDefaults)
                NiuBLECustomPresetStore.upsert(inactiveCustom, defaults: removalDefaults)
                removalDefaults.set("sentinel", forKey: "unrelated.device")
                NiuBLECustomPresetStore.remove(for: other, defaults: removalDefaults)
                check(NiuBLECustomPresetStore.active(for: nxWind, defaults: removalDefaults) == activeCustom &&
                      NiuBLECustomPresetStore.record(for: nxWind, defaults: removalDefaults) == activeCustom &&
                      NiuBLECustomPresetStore.record(for: other, defaults: removalDefaults) == nil &&
                      NiuBLECustomPresetStore.load(defaults: removalDefaults) == [activeCustom] &&
                      removalDefaults.string(forKey: NiuBLECustomPresetStore.selectedKey) == nxWind.rawValue &&
                      removalDefaults.string(forKey: "unrelated.device") == "sentinel",
                      "removing an inactive BLE custom keeps the active selection and other records")
                NiuBLECustomPresetStore.upsert(inactiveCustom, defaults: removalDefaults)
                NiuBLECustomPresetStore.remove(for: nxWind, defaults: removalDefaults)
                check(NiuBLECustomPresetStore.active(for: nxWind, defaults: removalDefaults) == nil &&
                      NiuBLECustomPresetStore.record(for: nxWind, defaults: removalDefaults) == nil &&
                      NiuBLECustomPresetStore.record(for: other, defaults: removalDefaults) == inactiveCustom &&
                      NiuBLECustomPresetStore.load(defaults: removalDefaults) == [inactiveCustom] &&
                      removalDefaults.string(forKey: NiuBLECustomPresetStore.selectedKey) == nil,
                      "removing the active BLE custom falls back to the same base model and keeps others")
                NiuBLECustomPresetStore.selectCustom(for: other, defaults: removalDefaults)
                check(NiuBLECustomPresetStore.active(for: other, defaults: removalDefaults) == inactiveCustom,
                      "other saved BLE custom remains selectable after active removal")
                if let replacement = NiuBLECustomPreset(baseModel: nxWind, protocolVersion: 20,
                                                        strategy20: .automatic) {
                    NiuBLECustomPresetStore.upsert(replacement, defaults: removalDefaults)
                    NiuBLECustomPresetStore.selectCustom(for: nxWind, defaults: removalDefaults)
                    check(NiuBLECustomPresetStore.record(for: nxWind, defaults: removalDefaults) == replacement &&
                          NiuBLECustomPresetStore.record(for: nxWind, defaults: removalDefaults) != activeCustom,
                          "a replacement record no longer matches the captured expected record")
                } else {
                    check(false, "fresh BLE replacement record")
                }
            } else {
                check(false, "fresh BLE removal records")
            }
        } else {
            check(false, "isolated BLE removal defaults")
        }

        defaults.set(Data("not-json".utf8), forKey: NiuBLECustomPresetStore.listKey)
        check(NiuBLECustomPresetStore.load(defaults: defaults).isEmpty,
              "corrupt custom storage is ignored")

        var stored = NiuBLETransportProfile(protocolVersion: 20)
        stored.strategy = .standard
        let storedManual = NiuBLETransportStrategyResolver.resolve(profile: stored, model: .play,
                                                                    liveProtocolVersion: 20)
        check(storedManual.requested == .standard && storedManual.effective == .standard,
              "saved manual strategy still wins without a custom override")
        let customCompatible = NiuBLETransportStrategyResolver.resolve(
            profile: nil, model: .wind, liveProtocolVersion: 21, customStrategy: .compatible)
        check(customCompatible.requested == .compatible &&
              customCompatible.effective == .compatible &&
              customCompatible.profile.strategy == .compatible &&
              customCompatible.profile.protocolVersion == 21,
              "custom manual compatible reaches live protocol 21 strategy")
        let customStandard = NiuBLETransportStrategyResolver.resolve(
            profile: stored, model: .play, liveProtocolVersion: 20, customStrategy: .standard)
        check(customStandard.requested == .standard && customStandard.effective == .standard &&
              customStandard.profile.strategy == .standard,
              "custom manual standard overrides model default compatibility")
        var storedRemembered = NiuBLETransportProfile(protocolVersion: 20)
        storedRemembered.strategy = .compatible
        storedRemembered.rememberedStrategy = .standard
        let customAuto = NiuBLETransportStrategyResolver.resolve(
            profile: storedRemembered, model: .play, liveProtocolVersion: 20, customStrategy: .automatic)
        check(customAuto.requested == .automatic && customAuto.effective == .compatible,
              "custom automatic keeps the model table rule and ignores old remembered values")
        let unsupported = NiuBLETransportStrategyResolver.resolve(
            profile: stored, model: .play, liveProtocolVersion: 10, customStrategy: .compatible)
        check(unsupported.effective == .standard && !unsupported.compatibilitySupported,
              "custom strategy never affects protocol 10")

        let wheelSuite = "CarWithin.NiuBLEWheelBindingSmoke." + UUID().uuidString
        guard let wheelDefaults = UserDefaults(suiteName: wheelSuite) else {
            preconditionFailure("isolated BLE wheel defaults")
        }
        defer { wheelDefaults.removePersistentDomain(forName: wheelSuite) }
        check(NiuWheelSettings.niuBLEOutputIdentifier == 203 &&
              NiuWheelSettings.enabledKey(output: NiuWheelSettings.niuBLEOutputIdentifier) !=
                NiuWheelSettings.enabledKey(output: NiuWheelSettings.niuOutputIdentifier),
              "BLE output wheel settings use a separate per-output key")
        NiuWheelSettings(enabled: true, invert: true, mapZoomEnabled: false)
            .save(defaults: wheelDefaults, output: NiuWheelSettings.niuBLEOutputIdentifier)
        let bleWheel = NiuWheelSettings.load(defaults: wheelDefaults,
                                             output: NiuWheelSettings.niuBLEOutputIdentifier)
        check(bleWheel.enabled && bleWheel.invert && !bleWheel.mapZoomEnabled &&
              NiuWheelSettings.load(defaults: wheelDefaults,
                                    output: NiuWheelSettings.niuOutputIdentifier) == NiuWheelSettings(),
              "BLE wheel toggle/invert persist only for the BLE output")
        let bleRouter = NiuWheelRouter(settings: bleWheel)
        bleRouter.bindBusinessSession()
        check(bleRouter.handle(NiuWheelDecodedCommand(source: .dashboardV21, appCommand: 2))
                == .rotated(direction: .previous, source: .vehicle),
              "BLE image notification rotation uses the shared decoder/router")
        bleRouter.unbindBusinessSession()
        check(bleRouter.handle(NiuWheelDecodedCommand(source: .dashboardV21, appCommand: 2)) == .noBusinessSession,
              "stopping/unbinding the BLE session immediately stops wheel routing")
        check(NiuBLEWheelSessionPolicy.isNotificationBound(sourceIsDashboardField: true,
                                                            dashboardSessionCurrent: false,
                                                            navigationProviderLive: false,
                                                            bluetoothImageSessionLive: true) &&
              NiuBLEWheelSessionPolicy.isNotificationBound(sourceIsDashboardField: true,
                                                            dashboardSessionCurrent: true,
                                                            navigationProviderLive: false,
                                                            bluetoothImageSessionLive: false) &&
              !NiuBLEWheelSessionPolicy.isNotificationBound(sourceIsDashboardField: true,
                                                             dashboardSessionCurrent: false,
                                                             navigationProviderLive: true,
                                                             bluetoothImageSessionLive: false) &&
              NiuBLEWheelSessionPolicy.isNotificationBound(sourceIsDashboardField: false,
                                                            dashboardSessionCurrent: false,
                                                            navigationProviderLive: true,
                                                            bluetoothImageSessionLive: false),
              "wheel notification binding preserves provisioning and BLE image sessions")
        check(NiuBLEWheelSessionPolicy.allowsDirectionDispatch(ownerMatches: true, running: true,
                                                               waitingForNetwork: false,
                                                               outputIsNIUOrBLE: true) &&
              !NiuBLEWheelSessionPolicy.allowsDirectionDispatch(ownerMatches: false, running: true,
                                                                 waitingForNetwork: false,
                                                                 outputIsNIUOrBLE: true) &&
              !NiuBLEWheelSessionPolicy.allowsDirectionDispatch(ownerMatches: true, running: false,
                                                                 waitingForNetwork: false,
                                                                 outputIsNIUOrBLE: true) &&
              !NiuBLEWheelSessionPolicy.allowsDirectionDispatch(ownerMatches: true, running: true,
                                                                 waitingForNetwork: true,
                                                                 outputIsNIUOrBLE: true) &&
              !NiuBLEWheelSessionPolicy.allowsDirectionDispatch(ownerMatches: true, running: true,
                                                                 waitingForNetwork: false,
                                                                 outputIsNIUOrBLE: false),
              "wheel direction dispatch requires active owner, running local mode and no wait")
    }

    static func quickSetupChecks() {
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
        }
        check(NiuQuickSetupClue.allCases == [.compatibleWiFi, .phoneHotspot, .instrumentWiFi,
                                             .wifiDirect, .bluetoothImage],
              "five quick setup clues keep the intended order")
        check(NiuQuickSetupClueResolution.mode(for: .compatibleWiFi) == .compatibleWiFi &&
              NiuQuickSetupClueResolution.mode(for: .instrumentWiFi) == .instrumentWiFi &&
              NiuQuickSetupClueResolution.mode(for: .wifiDirect) == .instrumentWiFi &&
              NiuQuickSetupClueResolution.mode(for: .bluetoothImage) == .niuBLE &&
              NiuQuickSetupClueResolution.mode(for: .phoneHotspot) == .compatibleWiFi,
              "five clues map explicitly; plain instrument Wi-Fi and Wi-Fi Direct stay out of compatible")
        check(NiuQuickSetupClueResolution.mode(for: .phoneHotspot,
                                               confirmedIOSFallback: false) == nil &&
              NiuQuickSetupClueResolution.mode(for: .phoneHotspot,
                                               confirmedIOSFallback: true) == .compatibleWiFi &&
              NiuQuickSetupClueResolution.mode(for: .wifiDirect,
                                               confirmedIOSFallback: false) == nil &&
              NiuQuickSetupClueResolution.mode(for: .wifiDirect,
                                               confirmedIOSFallback: true) == .instrumentWiFi &&
              NiuQuickSetupClueResolution.mode(for: .compatibleWiFi,
                                               confirmedIOSFallback: false) == .compatibleWiFi &&
              NiuQuickSetupClueResolution.mode(for: .instrumentWiFi,
                                               confirmedIOSFallback: false) == .instrumentWiFi,
              "iOS phone-hotspot and manual-join Wi-Fi Direct require explicit confirmation")
        check(NiuQuickSetupMode.compatibleWiFi.dashboardAP &&
              !NiuQuickSetupMode.instrumentWiFi.dashboardAP &&
              !NiuQuickSetupMode.niuBLE.dashboardAP,
              "only compatible Wi-Fi requests the Bluetooth-assisted dashboard AP")

        let vehicleA = String(repeating: "a", count: 64)
        let vehicleB = String(repeating: "b", count: 64)
        let digestRaw = "dashboard-digest-raw-value"
        guard let deviceA = NiuQuickSetupIdentity.deviceFingerprint(for: digestRaw),
              let deviceB = NiuQuickSetupIdentity.deviceFingerprint(for: "another-dashboard-digest"),
              let wifiA = NiuQuickSetupIdentity.wifiNetworkFingerprint(for: "NIU-123456"),
              let wifiB = NiuQuickSetupIdentity.wifiNetworkFingerprint(for: "NIU-654321") else {
            preconditionFailure("fingerprints")
        }
        check(NiuQuickSetupIdentity.isSHA256(deviceA) &&
              deviceA == NiuQuickSetupIdentity.deviceFingerprint(for: digestRaw) &&
              deviceA != deviceB && !deviceA.contains(digestRaw) &&
              NiuQuickSetupIdentity.deviceFingerprint(for: "   ") == nil &&
              NiuQuickSetupIdentity.isSHA256(wifiA) && wifiA == NiuQuickSetupIdentity.wifiNetworkFingerprint(for: "NIU-123456") &&
              wifiA != wifiB && !wifiA.contains("NIU-123456") &&
              NiuQuickSetupIdentity.wifiNetworkFingerprint(for: "   ") == nil,
              "device and dashboard-network fingerprints are stable hashes")

        let presetID = "11111111-1111-1111-1111-111111111111"
        let secondPresetID = "22222222-2222-2222-2222-222222222222"
        let wifi = NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                            mode: .compatibleWiFi, wifiCustomPresetID: presetID,
                                            deviceFingerprint: deviceA)
        let instrument = NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                                  mode: .instrumentWiFi,
                                                  wifiCustomPresetID: secondPresetID,
                                                  wifiNetworkFingerprint: wifiA)
        let ble = NiuQuickSetupAssociation(vehicleFingerprint: vehicleB, model: .nxWindPlus,
                                           mode: .niuBLE, bleBaseModelRaw: NiuPhotoModel.nxWindPlus.rawValue,
                                           bleProtocolVersion: 20, deviceFingerprint: deviceB)
        check(wifi?.isValid == true && instrument?.isValid == true && ble?.isValid == true,
              "compatible Wi-Fi, plain instrument Wi-Fi and BLE associations are valid")
        check(NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                       mode: .compatibleWiFi, wifiCustomPresetID: "not-a-uuid",
                                       deviceFingerprint: deviceA) == nil &&
              NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                       mode: .compatibleWiFi, wifiCustomPresetID: presetID,
                                       bleBaseModelRaw: "play", deviceFingerprint: deviceA) == nil &&
              NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                       mode: .compatibleWiFi, wifiCustomPresetID: presetID) == nil,
              "compatible Wi-Fi requires a valid custom ID and an exact device fingerprint")
        check(NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                       mode: .instrumentWiFi, wifiCustomPresetID: secondPresetID) == nil &&
              NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                       mode: .instrumentWiFi, wifiCustomPresetID: secondPresetID,
                                       deviceFingerprint: deviceA,
                                       wifiNetworkFingerprint: wifiA) == nil &&
              NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                       mode: .instrumentWiFi, wifiCustomPresetID: secondPresetID,
                                       bleProtocolVersion: 20,
                                       wifiNetworkFingerprint: wifiA) == nil,
              "plain instrument Wi-Fi requires a bound network and never requires or stores Bluetooth")
        check(NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                       mode: .niuBLE, bleBaseModelRaw: NiuPhotoModel.play.rawValue,
                                       bleProtocolVersion: 10, deviceFingerprint: deviceA) == nil &&
              NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .play,
                                       mode: .niuBLE, bleBaseModelRaw: NiuPhotoModel.wind.rawValue,
                                       bleProtocolVersion: 20, deviceFingerprint: deviceA) == nil &&
              NiuQuickSetupAssociation(vehicleFingerprint: "not-a-fingerprint", model: .play,
                                       mode: .compatibleWiFi, wifiCustomPresetID: presetID,
                                       deviceFingerprint: deviceA) == nil,
              "BLE association requires 20/21, matching base model and stable vehicle fingerprint")

        let suite = "CarWithin.NiuQuickSetupSmoke." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("isolated quick setup defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        check(NiuQuickSetupStore.load(defaults: defaults).isEmpty &&
              NiuQuickSetupStore.record(for: vehicleA, defaults: defaults) == nil,
              "empty quick setup store")
        check(NiuQuickSetupStore.upsert(wifi!, defaults: defaults) &&
              NiuQuickSetupStore.upsert(ble!, defaults: defaults) &&
              NiuQuickSetupStore.upsert(ble!, defaults: defaults) &&
              NiuQuickSetupStore.upsert(instrument!, defaults: defaults),
              "upserts persist valid associations")
        check(NiuQuickSetupStore.load(defaults: defaults).count == 2 &&
              NiuQuickSetupStore.record(for: vehicleA, defaults: defaults) == instrument &&
              NiuQuickSetupStore.record(for: vehicleB, defaults: defaults) == ble,
              "associations are keyed by stable vehicle fingerprint and replace duplicates")
        if let stored = defaults.data(forKey: NiuQuickSetupStore.listKey),
           let text = String(data: stored, encoding: .utf8) {
            check(!text.contains(digestRaw) && !text.contains("NIU-123456") &&
                  text.contains(secondPresetID) && text.contains(wifiA),
                  "store hashes device and network identifiers while keeping the configuration ID")
        } else {
            check(false, "association store data is readable")
        }
        NiuQuickSetupStore.remove(vehicleFingerprint: vehicleB, defaults: defaults)
        check(NiuQuickSetupStore.record(for: vehicleB, defaults: defaults) == nil &&
              NiuQuickSetupStore.record(for: vehicleA, defaults: defaults) == instrument,
              "removing one vehicle association leaves others intact")
        defaults.set(Data("not-json".utf8), forKey: NiuQuickSetupStore.listKey)
        check(NiuQuickSetupStore.load(defaults: defaults).isEmpty,
              "corrupt quick setup storage is safely ignored")
        defaults.removeObject(forKey: NiuQuickSetupStore.listKey)

        check(NiuQuickSetupDevicePolicy.matchesVehicle(boundPeerDigest: digestRaw,
                                                       savedDigest: digestRaw) &&
              !NiuQuickSetupDevicePolicy.matchesVehicle(boundPeerDigest: "other-peer",
                                                         savedDigest: digestRaw) &&
              !NiuQuickSetupDevicePolicy.matchesVehicle(boundPeerDigest: nil,
                                                         savedDigest: digestRaw) &&
              NiuQuickSetupDevicePolicy.isExactBinding(boundPeerDigest: digestRaw, selectedDigest: digestRaw) &&
              !NiuQuickSetupDevicePolicy.isExactBinding(boundPeerDigest: "other", selectedDigest: digestRaw) &&
              !NiuQuickSetupDevicePolicy.isExactBinding(boundPeerDigest: nil, selectedDigest: digestRaw),
              "Bluetooth devices match only through exact vehicle binding, never a shared model alone")
        check(NiuQuickSetupDevicePolicy.measuredProtocol(lastProtocol: 20, matchesVehicle: true) == 20 &&
              NiuQuickSetupDevicePolicy.measuredProtocol(lastProtocol: 21, matchesVehicle: true) == 21 &&
              NiuQuickSetupDevicePolicy.measuredProtocol(lastProtocol: 10, matchesVehicle: true) == nil &&
              NiuQuickSetupDevicePolicy.measuredProtocol(lastProtocol: nil, matchesVehicle: true) == nil &&
              NiuQuickSetupDevicePolicy.measuredProtocol(lastProtocol: 20, matchesVehicle: false) == nil,
              "BLE setup only accepts a matching device's own measured GATT 20/21")
        check(NiuQuickSetupReusePolicy.bleCustomPresetIsReusable(strategy: .automatic,
                                                                protocolVersion: 20,
                                                                expectedVersion: 20) &&
              !NiuQuickSetupReusePolicy.bleCustomPresetIsReusable(strategy: nil,
                                                                 protocolVersion: 20,
                                                                 expectedVersion: 20) &&
              !NiuQuickSetupReusePolicy.bleCustomPresetIsReusable(strategy: .standard,
                                                                 protocolVersion: 20,
                                                                 expectedVersion: 20) &&
              !NiuQuickSetupReusePolicy.bleCustomPresetIsReusable(strategy: .automatic,
                                                                 protocolVersion: 21,
                                                                 expectedVersion: 20),
              "BLE custom reuse requires an explicit automatic strategy for the measured protocol")

        let okEvidence = NiuQuickSetupReuseEvidence(configurationValid: true,
                                                    bindingMatchesVehicle: true,
                                                    bleProtocolMatches: true)
        check(NiuQuickSetupReusePolicy.resolve(associations: [], vehicleFingerprint: vehicleA,
                                               evidence: { _ in okEvidence }) == .none,
              "no quick setup association means no reuse")
        check(NiuQuickSetupReusePolicy.resolve(associations: [wifi!], vehicleFingerprint: vehicleA,
                                               evidence: { _ in okEvidence }) == .reuse(wifi!),
              "valid compatible Wi-Fi association is reused directly")
        check(NiuQuickSetupReusePolicy.resolve(associations: [instrument!], vehicleFingerprint: vehicleA,
                                               evidence: { _ in okEvidence }) == .reuse(instrument!),
              "valid plain instrument Wi-Fi association reuses without Bluetooth evidence")
        check(NiuQuickSetupReusePolicy.resolve(associations: [ble!], vehicleFingerprint: vehicleB,
                                               evidence: { _ in okEvidence }) == .reuse(ble!),
              "valid BLE association is reused only when live protocol matches")
        let badBLE = NiuQuickSetupReuseEvidence(configurationValid: true,
                                                bindingMatchesVehicle: true, bleProtocolMatches: false)
        check(NiuQuickSetupReusePolicy.resolve(associations: [ble!], vehicleFingerprint: vehicleB,
                                               evidence: { _ in badBLE }) == .stale(ble!),
              "BLE reuse is rejected when measured GATT no longer matches")
        check(NiuQuickSetupReusePolicy.resolve(associations: [wifi!], vehicleFingerprint: vehicleA,
                                               evidence: { _ in NiuQuickSetupReuseEvidence(configurationValid: false,
                                                                                           bindingMatchesVehicle: true,
                                                                                           bleProtocolMatches: true) }) == .stale(wifi!) &&
              NiuQuickSetupReusePolicy.resolve(associations: [instrument!], vehicleFingerprint: vehicleA,
                                               evidence: { _ in NiuQuickSetupReuseEvidence(configurationValid: true,
                                                                                           bindingMatchesVehicle: false,
                                                                                           bleProtocolMatches: false) }) == .stale(instrument!),
              "missing config or mismatched vehicle binding marks the link stale")
        let bleOnA = NiuQuickSetupAssociation(vehicleFingerprint: vehicleA, model: .nxWindPlus,
                                              mode: .niuBLE,
                                              bleBaseModelRaw: NiuPhotoModel.nxWindPlus.rawValue,
                                              bleProtocolVersion: 20, deviceFingerprint: deviceB)
        check(bleOnA?.isValid == true, "second vehicle-A association is valid")
        check(NiuQuickSetupReusePolicy.resolve(associations: [wifi!, wifi!], vehicleFingerprint: vehicleA,
                                               evidence: { _ in okEvidence }) == .reuse(wifi!) &&
              NiuQuickSetupReusePolicy.resolve(associations: [wifi!, bleOnA!], vehicleFingerprint: vehicleA,
                                               evidence: { _ in okEvidence }) == .conflict,
              "duplicate identical associations collapse but conflicting associations are never guessed")

        let baseSave = NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: false,
            observedProtocol: nil, mode: .compatibleWiFi)
        check(NiuQuickSetupSavePolicy.blocker(for: baseSave) == nil,
              "compatible Wi-Fi save requires an exact device and needs no pre-bound network")
        check(NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: false, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: false,
            observedProtocol: nil, mode: .compatibleWiFi)) == .busy &&
              NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: true, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: false,
            observedProtocol: nil, mode: .compatibleWiFi)) == .busy &&
              NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: true, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: false,
            observedProtocol: nil, mode: .compatibleWiFi)) == .busy &&
              NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: true,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: false,
            observedProtocol: nil, mode: .compatibleWiFi)) == .busy,
              "running, waiting, independent casting and locked editing block saving")
        check(NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleB,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: true,
            observedProtocol: nil, mode: .instrumentWiFi)) == .vehicleChanged &&
              NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: nil,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: true,
            observedProtocol: nil, mode: .instrumentWiFi)) == .vehicleUnavailable,
              "vehicle changes or missing account vehicle block saving")
        check(NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: false, deviceMatchesVehicle: false, wifiNetworkPresent: true,
            observedProtocol: nil, mode: .instrumentWiFi)) == nil &&
              NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: false, deviceMatchesVehicle: false, wifiNetworkPresent: false,
            observedProtocol: nil, mode: .instrumentWiFi)) == .wifiNetworkMissing,
              "plain instrument Wi-Fi requires only a bound dashboard network, never Bluetooth")
        check(NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: false, deviceMatchesVehicle: false, wifiNetworkPresent: true,
            observedProtocol: nil, mode: .compatibleWiFi)) == .deviceMissing &&
              NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: false, wifiNetworkPresent: true,
            observedProtocol: 20, mode: .niuBLE)) == .deviceMismatch,
              "compatible Wi-Fi and BLE still require a bound device")
        check(NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: false,
            observedProtocol: nil, mode: .niuBLE)) == .protocolUnrecognized &&
              NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: false,
            observedProtocol: 10, mode: .niuBLE)) == .protocolUnrecognized &&
              NiuQuickSetupSavePolicy.blocker(for: NiuQuickSetupSaveContext(
            editable: true, running: false, waitingForNetwork: false, independentCasting: false,
            expectedVehicleFingerprint: vehicleA, currentVehicleFingerprint: vehicleA,
            devicePresent: true, deviceMatchesVehicle: true, wifiNetworkPresent: false,
            observedProtocol: 21, mode: .niuBLE)) == nil,
              "BLE save requires measured GATT 20/21 and accepts a valid observation")

        check(NiuQuickSetupRecommendationPolicy.recommend(localCapability: "unknown",
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: false) == nil &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: "wifi",
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: false) == nil &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: "bleImage",
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: false) == .bluetoothImage &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: "wifi",
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: true,
                                                          hasActiveInstrumentWiFiPreset: false) == .compatibleWiFi &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: "wifi",
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: true) == .instrumentWiFi &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: "wifi",
                                                          hasActiveBLEPreset: true,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: false) == .bluetoothImage &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: "wifi",
                                                          hasActiveBLEPreset: true,
                                                          hasActiveCompatibleWiFiPreset: true,
                                                          hasActiveInstrumentWiFiPreset: false) == nil &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: "wifi",
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: true,
                                                          hasActiveInstrumentWiFiPreset: true) == nil,
              "recommendations distinguish saved modes and never guess between Wi-Fi clues from a generic capability")
        check(NiuQuickSetupRecommendationPolicy.visibleClues(accountWifiNavigation: false) ==
              [.compatibleWiFi, .phoneHotspot, .instrumentWiFi, .wifiDirect, .bluetoothImage] &&
              NiuQuickSetupRecommendationPolicy.visibleClues(accountWifiNavigation: true) ==
              [.compatibleWiFi, .phoneHotspot, .instrumentWiFi, .wifiDirect] &&
              !NiuQuickSetupRecommendationPolicy.allows(.bluetoothImage, accountWifiNavigation: true) &&
              NiuQuickSetupRecommendationPolicy.allows(.bluetoothImage, accountWifiNavigation: false),
              "wifi_navigation=true hides only Bluetooth image; unknown or false keeps it")
        check(NiuQuickSetupRecommendationPolicy.recommend(localCapability: "bleImage",
                                                          hasActiveBLEPreset: true,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: false,
                                                          accountWifiNavigation: true) == .instrumentWiFi &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: nil,
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: false,
                                                          accountWifiNavigation: true) == .instrumentWiFi &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: nil,
                                                          hasActiveBLEPreset: true,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: false,
                                                          accountWifiNavigation: true) == .instrumentWiFi &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: "bleImage",
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: false,
                                                          accountWifiNavigation: false) == .bluetoothImage,
              "wifi_navigation=true never recommends Bluetooth image and falls back to Dashboard Wi-Fi")
        check(NiuQuickSetupRecommendationPolicy.recommend(localCapability: nil,
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: true,
                                                          hasActiveInstrumentWiFiPreset: false,
                                                          accountWifiNavigation: true) == .compatibleWiFi &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: nil,
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: false,
                                                          hasActiveInstrumentWiFiPreset: true,
                                                          accountWifiNavigation: true) == .instrumentWiFi &&
              NiuQuickSetupRecommendationPolicy.recommend(localCapability: nil,
                                                          hasActiveBLEPreset: false,
                                                          hasActiveCompatibleWiFiPreset: true,
                                                          hasActiveInstrumentWiFiPreset: true,
                                                          accountWifiNavigation: true) == nil,
              "a reliable current-vehicle Wi-Fi match wins before the Dashboard Wi-Fi hint; ambiguous matches stay unselected")
    }

    static func main() async {
        do {
            try await cloudAuthChecks()
        } catch {
            fatalError("NiuBLEProjectionSmoke cloud auth checks failed: \(error)")
        }
        photoPolicyChecks()
        photoContinuityChecks()
        hotspotGrantChecks()
        v21SlowTimingChecks()
        transportStrategyChecks()
        blePresetAndWheelChecks()
        quickSetupChecks()
        compatibilitySessionChecks()
        v21StandardWriteChecks()
        v21NavigationLifecycleChecks()
        v21ConfiguredTimeoutChecks()
        autoSwitchAndKeepAlivePolicyChecks()
        var autoPhotos = NiuBLEPhotoAutoStart()
        autoPhotos.arm(epoch: 1, projection: false, busy: false)
        precondition(!autoPhotos.claim(epoch: 1, authorized: true, busy: false, ready: true))
        autoPhotos.arm(epoch: 2, projection: true, busy: false)
        precondition(!autoPhotos.claim(epoch: 2, authorized: true, busy: false, ready: false))
        precondition(autoPhotos.claim(epoch: 2, authorized: true, busy: false, ready: true))
        precondition(!autoPhotos.claim(epoch: 2, authorized: true, busy: false, ready: true))
        autoPhotos.arm(epoch: 3, projection: true, busy: false)
        autoPhotos.cancel()
        precondition(!autoPhotos.claim(epoch: 3, authorized: true, busy: false, ready: true))
        autoPhotos.arm(epoch: 4, projection: true, busy: false)
        precondition(!autoPhotos.claim(epoch: 5, authorized: true, busy: false, ready: true))
        autoPhotos.arm(epoch: 6, projection: true, busy: false)
        precondition(!autoPhotos.claim(epoch: 6, authorized: false, busy: false, ready: true))
        autoPhotos.arm(epoch: 7, projection: true, busy: true)
        precondition(!autoPhotos.claim(epoch: 7, authorized: true, busy: false, ready: true))

        let reportedFeatures: [[String: Any]] = [
            ["featureName": "wifi_navigation", "isSupport": true],
            ["feature_name": "bluetooth_pic_navigation", "is_support": 0],
            ["featureName": "p2p_navigation", "isSupport": "1"],
            ["featureName": "p2p_navigation", "isSupport": false],
            ["featureName": "sup_conf_network", "isSupport": "unknown"],
            ["featureName": "other", "isSupport": true]
        ]
        precondition(NiuKqiCloud.projectionFeatures(["features": reportedFeatures]) ==
            ["wifi_navigation": true, "bluetooth_pic_navigation": false])
        precondition(NiuKqiCloud.projectionFeatures([:]).isEmpty)
        for bus in [0, 1, 2] {
            precondition(NiuKqiCloud.projectionFeatures(["bus_protocol_type": bus])["can_bus"] == (bus == 1))
        }
        precondition(NiuKqiCloud.projectionFeatures(["bus_protocol_type": 21])["can_bus"] == nil)
        let numericInfo: [String: Any] = [
            "features": [["featureType": 16, "isSupport": 1], ["featureType": 17, "isSupport": 1],
                         ["featureType": 52, "isSupport": 0]],
            "featureDic": ["17": ["isSupport": 0], "18": ["isSupport": 1], "54": ["isSupport": 1]]
        ]
        precondition(NiuKqiCloud.projectionFeatures(numericInfo) == [
            "cast_navigation": true, "bluetooth_pic_navigation": true,
            "sup_conf_network": false, "p2p_navigation": true])
        precondition(NiuKqiCloud.projectionFeatures([
            "features": [["featureName": "dashboard_ble", "isSupport": "1"]]
        ]) == ["dashboard_ble": true])
        let dashboardConflict = NiuKqiCloud.projectionFeatures([
            "features": [["featureName": "dashboard_ble", "isSupport": true],
                         ["feature_name": "dashboard_ble", "is_support": 0]]
        ])
        precondition(dashboardConflict["dashboard_ble"] == nil,
                     "conflicting dashboard_ble declarations stay unknown")
        precondition(NiuKqiCloud.projectionFeatures([
            "featureDic": ["99": ["featureName": "dashboard_ble", "isSupport": 1]]
        ]) == ["dashboard_ble": true])
        precondition(NiuKqiCloud.projectionFeatures([
            "features": [["featureType": 16, "isSupport": 1]],
            "featureDic": ["99": ["featureName": "dashboard_ble", "isSupport": 1, "featureType": 16]]
        ]) == ["cast_navigation": true, "dashboard_ble": true],
            "unknown featureDic id must only parse the explicitly named dashboard_ble")
        precondition(NiuKqiCloud.projectionFeatures([
            "features": [["featureType": 53, "isSupport": 1]]
        ]) == [:], "unnamed numeric dashboard ids are never guessed")
        precondition(NiuKqiCloud.screenSize("800x480") == "800×480")
        precondition(NiuKqiCloud.screenSize("invalid") == nil)
        precondition(NiuKqiCloud.shouldRetryVehicleList(URLError(.timedOut)))
        precondition(!NiuKqiCloud.shouldRetryVehicleList(URLError(.cancelled)))
        precondition(!NiuKqiCloud.vehicleListFailureMessage(NiuKqiError.message("private-data")).contains("private-data"))
        precondition(NiuKqiCloud.vehicleListFailureMessage(NiuKqiError.message("private-data")) ==
                     "账户已登录，但未能读取车辆列表。请在小牛 APP 中重新登录账号然后回到 Carwithin 重新登录账号尝试，或检查网络后重试。")
        let art = NiuVehicleArt.parse(["index_scooter_img": "//img.niu.com/car.png",
                                       "list_scooter_img": "http://img.niucache.com/list.png",
                                       "index_scooter_img_dark": "https://img.niu.net/night.png"])
        precondition(art.day.map(\.absoluteString) == ["https://img.niu.com/car.png", "https://img.niucache.com/list.png"])
        precondition(art.night.first?.lastPathComponent == "night.png")
        for bad in ["https://niu.com.example.org/a", "https://user@niu.com/a", "file:///a", "https://badniu.com/a", ""] {
            precondition(NiuVehicleArt.parse(["index_scooter_img": bad]) == NiuVehicleArt())
        }
        let domesticCars = try? NiuKqiCloud.parseBoundVehicles(["data": ["items": [
            ["sn_id": " TEST0001 ", "scooter_name": "A", "sku_name": "NX", "product_type": "B"],
            ["sn_id": "TEST0002", "sku_name": "", "product_type": "NXT"], ["sn": "TEST0001"]
        ]]])
        precondition(domesticCars?.map { $0.sn } == ["TEST0001", "TEST0002"])
        precondition(domesticCars?.first?.selectionLabel == "A · NX · SN …0001")
        precondition(domesticCars?.last?.model == "NXT")
        let accountCars = try? NiuKqiCloud.parseBoundVehicles(["data": [
            ["sn": " TEST0001 ", "name": "A", "skuName": "NX"],
            ["sn": "TEST0002", "model": "NXT"], ["sn": "TEST0001"]
        ]])
        precondition(accountCars?.count == 2 && accountCars?.first?.selectionLabel == "A · NX · SN …0001")
        precondition((try? NiuKqiCloud.parseBoundVehicles(["data": ["list": [["sn": "TEST0001"]]]]))?.count == 1)
        precondition((try? NiuKqiCloud.parseBoundVehicles(["data": [[String: Any]]()]))?.isEmpty == true)
        precondition((try? NiuKqiCloud.parseBoundVehicles(["data": [["sn": " "]]])) == nil)
        func batteryResponse(_ data: [String: Any], status: Any = 0) -> [String: Any] {
            ["status": status, "data": data]
        }
        precondition(NiuKqiCloud.parseBatteryInfo(response: ["data": [String: Any]()]) == nil)
        precondition(NiuKqiCloud.parseBatteryInfo(response: batteryResponse(["estimatedMileage": 12], status: 1)) == nil)
        precondition(NiuKqiCloud.parseBatteryInfo(response: batteryResponse(["estimatedMileage": 12], status: "bad")) == nil)
        precondition(NiuKqiCloud.parseBatteryInfo(response: batteryResponse(["estimatedMileage": 12], status: "0"))?.estimatedMileageKm == 12)

        let zeroBatteryData: [String: Any] = [
            "batteries": ["compartmentA": ["isConnected": true, "batteryCharging": 0] as [String: Any]],
            "estimatedMileage": 0
        ]
        let zeroBattery = NiuKqiCloud.parseBatteryInfo(response: batteryResponse(zeroBatteryData))
        precondition(zeroBattery?.socPercent == 0 && zeroBattery?.estimatedMileageKm == 0)

        let decimalBatteryData: [String: Any] = [
            "batteries": [
                "compartmentA": ["isConnected": true, "batteryCharging": "54.5"] as [String: Any],
                "compartmentB": ["isConnected": true, "batteryCharging": 55.75] as [String: Any]
            ],
            "estimatedMileage": "12.5"
        ]
        let decimalBattery = NiuKqiCloud.parseBatteryInfo(response: batteryResponse(decimalBatteryData))
        precondition(decimalBattery?.socPercent == 54.5 && decimalBattery?.estimatedMileageKm == 12.5)

        let socOnlyData: [String: Any] = [
            "batteries": ["compartmentA": ["isConnected": true, "batteryCharging": 42.5] as [String: Any]]
        ]
        let socOnly = NiuKqiCloud.parseBatteryInfo(response: batteryResponse(socOnlyData))
        precondition(socOnly?.socPercent == 42.5 && socOnly?.estimatedMileageKm == nil)

        let mileageOnlyNoBatteries = NiuKqiCloud.parseBatteryInfo(response: batteryResponse(["estimatedMileage": "88.5"]))
        precondition(mileageOnlyNoBatteries?.socPercent == nil && mileageOnlyNoBatteries?.estimatedMileageKm == 88.5)
        let disconnectedData: [String: Any] = [
            "batteries": [
                "compartmentA": ["isConnected": false, "batteryCharging": 50] as [String: Any],
                "compartmentB": ["isConnected": true, "batteryCharging": 0] as [String: Any]
            ],
            "centreCtrlBattery": "90",
            "estimatedMileage": 9999
        ]
        let disconnectedBattery = NiuKqiCloud.parseBatteryInfo(response: batteryResponse(disconnectedData))
        precondition(disconnectedBattery?.socPercent == 0 && disconnectedBattery?.estimatedMileageKm == 9999)

        let invalidBothData: [String: Any] = [
            "batteries": ["compartmentA": ["isConnected": true, "batteryCharging": "abc"] as [String: Any]],
            "estimatedMileage": "nan"
        ]
        precondition(NiuKqiCloud.parseBatteryInfo(response: batteryResponse(invalidBothData)) == nil)
        let boundsData: [String: Any] = [
            "batteries": ["compartmentA": ["isConnected": true, "batteryCharging": 100.1] as [String: Any]],
            "estimatedMileage": 9999.1
        ]
        precondition(NiuKqiCloud.parseBatteryInfo(response: batteryResponse(boundsData)) == nil)
        let partialInvalidRangeData: [String: Any] = [
            "batteries": ["compartmentA": ["isConnected": true, "batteryCharging": "100"] as [String: Any]],
            "estimatedMileage": "10000"
        ]
        let partialInvalidRange = NiuKqiCloud.parseBatteryInfo(response: batteryResponse(partialInvalidRangeData))
        precondition(partialInvalidRange?.socPercent == 100 && partialInvalidRange?.estimatedMileageKm == nil)
        let partialInvalidSOCData: [String: Any] = [
            "batteries": ["compartmentA": ["isConnected": true, "batteryCharging": -1] as [String: Any]],
            "estimatedMileage": 0
        ]
        let partialInvalidSOC = NiuKqiCloud.parseBatteryInfo(response: batteryResponse(partialInvalidSOCData))
        precondition(partialInvalidSOC?.socPercent == nil && partialInvalidSOC?.estimatedMileageKm == 0)
        smokeWheelParsingChecks()
        let carA = NiuKqiBoundVehicle(sn: "TEST0001", name: "A", model: "NXT")
        let carB = NiuKqiBoundVehicle(sn: "TEST0002", name: "B", model: "NX")
        precondition(NiuKqiBoundVehicle.unique([carA, carB, carA]) == [carA, carB])
        let twin = NiuKqiBoundVehicle(sn: "OTHER0001", name: carA.name, model: carA.model)
        precondition(twin.selectionLabel == carA.selectionLabel)
        precondition(NiuKqiBoundVehicle.switchable([carA, carA], currentSN: carA.sn).isEmpty)
        precondition(NiuKqiBoundVehicle.switchable([carA, twin], currentSN: "0001").isEmpty)
        precondition(NiuKqiBoundVehicle.switchable([carA, twin, carA], currentSN: twin.sn) == [carA, twin])
        precondition(carB.selectionLabel.contains("0002") && !carB.selectionLabel.contains("TEST"))
        let summaryCar = NiuKqiBoundVehicle(sn: "TEST1234", name: "U MAX", model: "U MAX 动力版 哑光珍珠白")
        precondition(NiuKqiBoundVehicle.savedSummary(summaryCar.selectionLabel) == "U MAX\nU MAX 动力版 哑光珍珠白 · SN …1234")
        precondition(NiuKqiBoundVehicle.savedSummary("通勤 · NX · 蓝 · SN …****") == "通勤\nNX · 蓝 · SN …****")
        precondition(NiuKqiBoundVehicle.savedSummary("通勤 · SN …0001") == "通勤\nSN …0001")
        precondition(NiuKqiBoundVehicle.savedSummary("NIU Link · AB12") == "NIU Link · AB12")
        let savedPeer = UUID()
        let savedCredential = NiuKqiCredentials(bleMac: "00:11:22:33:44:55", blePassword: "test-value",
            bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: 20)
        let savedVehicle = NiuSavedVehicle(credential: savedCredential, peer: savedPeer)
        let encodedVehicle = try! JSONEncoder().encode(savedVehicle)
        let restoredVehicle = try! JSONDecoder().decode(NiuSavedVehicle.self, from: encodedVehicle)
        precondition(restoredVehicle == savedVehicle && restoredVehicle.credential.validForStorage)
        precondition(restoredVehicle.permits(savedPeer) && !restoredVehicle.permits(UUID()))
        precondition(!String(reflecting: restoredVehicle).contains("test-value"))
        let refreshedCredential = NiuKqiCredentials(
            bleMac: "00-11-22-33-44-55", blePassword: "fresh-value",
            bleAes: "new-aes", bleSign: nil, bleName: nil, protocolVersion: 21)
        precondition(NiuKqiCredentialUpdate.sameVehicle(savedCredential, refreshedCredential),
                     "same normalized MAC matches across separator/case formatting")
        let mixedCaseMac = NiuKqiCredentials(
            bleMac: "00:11:22:33:EE:FF", blePassword: "test-value",
            bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: 20)
        let lowerCaseMac = NiuKqiCredentials(
            bleMac: "00-11-22-33-ee-ff", blePassword: "test-value",
            bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: 20)
        precondition(NiuKqiCredentialUpdate.sameVehicle(mixedCaseMac, lowerCaseMac),
                     "same MAC matches case-insensitively")
        let otherVehicleSameTail = NiuKqiCredentials(
            bleMac: "FF:EE:DD:CC:44:55", blePassword: "fresh-value",
            bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: 20)
        precondition(!NiuKqiCredentialUpdate.sameVehicle(savedCredential, otherVehicleSameTail),
                     "same masked tail is not the same vehicle")
        let invalidRefreshed = NiuKqiCredentials(
            bleMac: "00:11:22:33:44:55", blePassword: "",
            bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: 20)
        precondition(!NiuKqiCredentialUpdate.sameVehicle(savedCredential, invalidRefreshed) &&
                     NiuKqiCredentialUpdate.merged(existing: savedCredential,
                                                   refreshed: invalidRefreshed) == nil,
                     "invalid refreshed credential cannot replace saved vehicle")
        let existingMeta = NiuKqiCredentials(
            bleMac: "00:11:22:33:44:55", blePassword: "test-value",
            bleAes: "old-aes", bleSign: "old-sign", bleName: "Old BLE",
            protocolVersion: 20, vehicleLabel: "A · NX · SN …0001",
            projectionFeatures: ["wifi_navigation": true, "can_bus": false],
            panelSize: "800×480")
        let partial = NiuKqiCredentials(
            bleMac: "00:11:22:33:44:55", blePassword: "fresh-value",
            bleAes: nil, bleSign: nil, bleName: nil, protocolVersion: 21,
            vehicleLabel: nil, projectionFeatures: nil, panelSize: nil)
        let partialRefresh = NiuKqiCredentialUpdate.merged(existing: existingMeta, refreshed: partial)
        precondition(partialRefresh?.blePassword == "fresh-value" &&
                     partialRefresh?.protocolVersion == 21 &&
                     partialRefresh?.vehicleLabel == "A · NX · SN …0001" &&
                     partialRefresh?.panelSize == "800×480" &&
                     partialRefresh?.bleName == "Old BLE" &&
                     partialRefresh?.bleAes == "old-aes" &&
                     partialRefresh?.bleSign == "old-sign" &&
                     partialRefresh?.projectionFeatures == ["wifi_navigation": true, "can_bus": false],
                     "partial refresh keeps existing metadata")
        let richer = NiuKqiCredentials(
            bleMac: "00:11:22:33:44:55", blePassword: "fresh-value",
            bleAes: "new-aes", bleSign: nil, bleName: "New BLE", protocolVersion: 20,
            vehicleLabel: "A · NX · SN …0001", projectionFeatures: ["can_bus": true, "dashboard_ble": true],
            panelSize: "1024×768")
        let mergedRicher = NiuKqiCredentialUpdate.merged(existing: existingMeta, refreshed: richer)
        precondition(mergedRicher?.blePassword == "fresh-value" &&
                     mergedRicher?.projectionFeatures == ["wifi_navigation": true, "can_bus": true,
                                                         "dashboard_ble": true] &&
                     mergedRicher?.panelSize == "1024×768" &&
                     mergedRicher?.bleName == "New BLE" &&
                     mergedRicher?.bleAes == "new-aes" &&
                     mergedRicher?.bleSign == "old-sign",
                     "refreshed metadata merges without dropping existing flags")
        precondition(NiuKqiCredentialUpdate.merged(existing: existingMeta,
                                                   refreshed: otherVehicleSameTail) == nil,
                     "mismatched vehicle merge denied")
        let memoryNow = Date(timeIntervalSince1970: 1_700_000_000)
        let liveSession = NiuKqiCloudSession(token: "test-token", region: .domestic, appId: "test-app",
                                             expiresAt: memoryNow.addingTimeInterval(60))
        NiuKqiCloudMemorySession.clear()
        NiuKqiCloudMemorySession.set(session: liveSession, sn: " TEST0001 ")
        let generationBefore = NiuKqiCloudMemorySession.currentGeneration()
        let liveSnapshot = NiuKqiCloudMemorySession.current()
        precondition(liveSnapshot?.sn == "TEST0001" && liveSnapshot?.generation == generationBefore)
        precondition(liveSnapshot?.isUsable(now: memoryNow) == true)
        precondition(liveSnapshot?.isUsable(now: memoryNow.addingTimeInterval(60)) == false,
                     "expired cloud session is not usable")
        let expiredSession = NiuKqiCloudSession(token: "test-token", region: .overseas,
                                                appId: "test-app", expiresAt: memoryNow)
        precondition(NiuKqiCloudMemorySnapshot(session: expiredSession, sn: "TEST0001", generation: 1)
                        .isUsable(now: memoryNow) == false)
        let emptyTokenSession = NiuKqiCloudSession(token: "", region: .domestic, appId: "test-app")
        precondition(NiuKqiCloudMemorySnapshot(session: emptyTokenSession, sn: "TEST0001", generation: 1)
                        .isUsable(now: memoryNow) == false)
        NiuKqiCloudMemorySession.set(session: liveSession, sn: "TEST0002")
        let newerGeneration = NiuKqiCloudMemorySession.currentGeneration()
        precondition(newerGeneration > generationBefore)
        NiuKqiCloudMemorySession.invalidate(ifGeneration: generationBefore)
        precondition(NiuKqiCloudMemorySession.current()?.sn == "TEST0002" &&
                     NiuKqiCloudMemorySession.currentGeneration() == newerGeneration,
                     "stale generation cannot clear newer session")
        NiuKqiCloudMemorySession.invalidate(ifGeneration: newerGeneration)
        precondition(NiuKqiCloudMemorySession.current() == nil &&
                     NiuKqiCloudMemorySession.currentGeneration() == newerGeneration + 1,
                     "matching generation invalidates session")
        NiuKqiCloudMemorySession.clear()
        var failures = 0
        var total = 0
        // Keep the Actions log bounded so runner buffering cannot drop the
        // failing assertions at the end of this suite. Preserve local detail.
        let verbose = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] != "true"

        func check(_ condition: Bool, _ name: String) {
            total += 1
            if condition {
                if verbose { print("ok - \(name)") }
            } else {
                print("FAIL - \(name)")
                failures += 1
            }
        }

        do {
            let wind = NiuLiveVehicleConnectionContext(peerIdentifier: UUID(), connectionGeneration: 7, protocolVersion: 20)
            let handshake = NiuKqiHandshake(password: "0123456789abcdef", mac: nil, protocolVersion: 20,
                                            now: 1700000000, randomSource: { _ in "aabbccdd" })
            guard case .send(let first) = handshake.start() else { fatalError("missing first request") }
            let agreed = "223344556677889900aabbccddeeff11"
            let firstKey = String(first.dropFirst(6).prefix(32))
            let reply = "01b400" + (try NiuKqiCrypto.aes(agreed, key: firstKey, decrypt: false))
            guard case .send = handshake.accept(reply + NiuKqiCrypto.checksum(reply)) else {
                fatalError("missing second request")
            }
            let confirmation = "019400" + (try NiuKqiCrypto.aes(String(repeating: "00", count: 16),
                                                               key: agreed, decrypt: false))
            let ack = confirmation + NiuKqiCrypto.checksum(confirmation)
            guard case .authorized(let negotiated) = handshake.accept(ack) else { fatalError("missing session") }
            check(negotiated == agreed, "v20 confirmation preserves negotiated photo session")
            if case .authorized = handshake.accept(ack) { check(false, "duplicate confirmation") }
            // Scoped FX Pro 2025 ticket handshake (verified DID): deterministic vectors.
            let fxPassword = "0123456789abcdef"
            let fxDID = "a0b1c2d3e4f5"
            let fxNow = 1700000000
            for fxProtocol in [20, 21] {
                let rngValues = ["aabbccdd", "11223344"]
                var rngIndex = 0
                let fxHandshake = NiuKqiHandshake(password: fxPassword, mac: "ffffffffffff",
                                                  protocolVersion: fxProtocol,
                                                  verifiedDID: fxDID, now: fxNow,
                                                  randomSource: { _ in
                    defer { rngIndex += 1 }
                    return rngValues[min(rngIndex, rngValues.count - 1)]
                })
                guard case .send(let fxFirst) = fxHandshake.start() else {
                    fatalError("missing FX first request")
                }
                let expectedFirstKey = try! NiuKqiCrypto.firstKey(password: fxPassword, mac: fxDID,
                                                                  now: fxNow, random: "aabbccdd")
                check(fxFirst == "013401" + expectedFirstKey
                        + NiuKqiCrypto.checksum("013401" + expectedFirstKey),
                      "FX v\(fxProtocol) first key uses ticket DID and account password")
                let fxFirstKey = String(fxFirst.dropFirst(6).prefix(32))
                let fxSession = "aabbccdd223344556677889900aabbcc"
                let fxB4Cipher = try! NiuKqiCrypto.aes(fxSession, key: fxFirstKey, decrypt: false)
                let fxB4 = "01b400" + fxB4Cipher
                guard case .send(let fxSecond) = fxHandshake.accept(
                    fxB4 + NiuKqiCrypto.checksum(fxB4)) else {
                    fatalError("missing FX second request")
                }
                let fxExpectedPlain = "22334455" + "11223344" + "000000000000"
                let fxExpectedSealed = fxExpectedPlain + NiuKqiCrypto.crc16Hex(fxExpectedPlain)
                let fxExpectedSecond = "011400" + (try! NiuKqiCrypto.aes(fxExpectedSealed,
                                                                         key: fxSession, decrypt: false))
                check(fxSecond == fxExpectedSecond + NiuKqiCrypto.checksum(fxExpectedSecond),
                      "FX v\(fxProtocol) 0114 uses B4 bytes 4..7 + independent fresh random")
                let fxConfirmationPlain = "11223344" + String(repeating: "00", count: 12)
                check(fxSession.count == 32 && fxExpectedSealed.count == 32
                        && fxConfirmationPlain.count == 32,
                      "FX v\(fxProtocol) handshake AES fixtures are 16 bytes")
                let fxConfirmation = "019400" + (try! NiuKqiCrypto.aes(fxConfirmationPlain,
                                                                       key: fxSession, decrypt: false))
                guard case .authorized(let fxNegotiated) = fxHandshake.accept(
                    fxConfirmation + NiuKqiCrypto.checksum(fxConfirmation)) else {
                    fatalError("missing FX session")
                }
                check(fxNegotiated == fxSession,
                      "FX v\(fxProtocol) returns negotiated B4 session")
                if case .authorized = fxHandshake.accept(
                    fxConfirmation + NiuKqiCrypto.checksum(fxConfirmation)) {
                    check(false, "FX v\(fxProtocol) duplicate confirmation")
                }
            }
            // Wrong B4 echo fails closed.
            let wrongB4Handshake = NiuKqiHandshake(password: fxPassword, mac: nil,
                                                   protocolVersion: 20, verifiedDID: fxDID,
                                                   now: fxNow, randomSource: { _ in "aabbccdd" })
            guard case .send(let wrongB4First) = wrongB4Handshake.start() else {
                fatalError("missing FX wrong-echo request")
            }
            let wrongB4Key = String(wrongB4First.dropFirst(6).prefix(32))
            let wrongB4Plain = "aabbccde223344556677889900aabbcc"
            check(wrongB4Plain.count == 32, "FX wrong B4 AES fixture is 16 bytes")
            let wrongB4Frame = "01b400" + (try! NiuKqiCrypto.aes(wrongB4Plain, key: wrongB4Key,
                                                                 decrypt: false))
            if case .protocolError = wrongB4Handshake.accept(
                wrongB4Frame + NiuKqiCrypto.checksum(wrongB4Frame)) {
                check(true, "FX B4 rejects mismatched first random echo")
            } else {
                check(false, "FX B4 rejects mismatched first random echo")
            }
            // Wrong 0194 echo fails closed.
            let wrongAckRng = ["aabbccdd", "11223344"]
            var wrongAckIndex = 0
            let wrongAckHandshake = NiuKqiHandshake(password: fxPassword, mac: nil,
                                                    protocolVersion: 21, verifiedDID: fxDID,
                                                    now: fxNow, randomSource: { _ in
                defer { wrongAckIndex += 1 }
                return wrongAckRng[min(wrongAckIndex, wrongAckRng.count - 1)]
            })
            guard case .send(let wrongAckFirst) = wrongAckHandshake.start() else {
                fatalError("missing FX wrong-ack first request")
            }
            let wrongAckKey = String(wrongAckFirst.dropFirst(6).prefix(32))
            let wrongAckB4 = "01b400" + (try! NiuKqiCrypto.aes("aabbccdd223344556677889900aabbcc",
                                                               key: wrongAckKey, decrypt: false))
            guard case .send = wrongAckHandshake.accept(
                wrongAckB4 + NiuKqiCrypto.checksum(wrongAckB4)) else {
                fatalError("missing FX wrong-ack second request")
            }
            let wrongAckPlain = "aabbccdd" + String(repeating: "00", count: 12)
            check(wrongAckPlain.count == 32, "FX wrong 0194 AES fixture is 16 bytes")
            let wrongAck = "019400" + (try! NiuKqiCrypto.aes(wrongAckPlain,
                                                              key: "aabbccdd223344556677889900aabbcc",
                                                              decrypt: false))
            if case .protocolError = wrongAckHandshake.accept(
                wrongAck + NiuKqiCrypto.checksum(wrongAck)) {
                check(true, "FX 0194 rejects mismatched fresh random echo")
            } else {
                check(false, "FX 0194 rejects mismatched fresh random echo")
            }
            // Missing password / invalid DID / reused fresh random fail closed.
            let missingCred = NiuKqiCredentials(bleMac: "00:11:22:33:44:55", blePassword: "",
                                                bleAes: nil, bleSign: nil, bleName: nil,
                                                protocolVersion: 20)
            let missingCredSession = NiuKqiAuthSession(credentials: missingCred, verifiedDID: fxDID,
                                                       now: fxNow, randomSource: { _ in "aabbccdd" })
            if case .done(.failed) = missingCredSession.start() {
                check(true, "FX scoped session rejects missing password")
            } else {
                check(false, "FX scoped session rejects missing password")
            }
            let invalidDIDHandshake = NiuKqiHandshake(password: fxPassword, mac: nil,
                                                      protocolVersion: 20, verifiedDID: "not-a-did",
                                                      now: fxNow, randomSource: { _ in "aabbccdd" })
            if case .protocolError = invalidDIDHandshake.start() {
                check(true, "FX scoped handshake rejects invalid ticket DID")
            } else {
                check(false, "FX scoped handshake rejects invalid ticket DID")
            }
            let reusedRandom = NiuKqiHandshake(password: fxPassword, mac: nil,
                                               protocolVersion: 20, verifiedDID: fxDID,
                                               now: fxNow, randomSource: { _ in "aabbccdd" })
            guard case .send(let reusedFirst) = reusedRandom.start() else {
                fatalError("missing FX reused-random request")
            }
            let reusedKey = String(reusedFirst.dropFirst(6).prefix(32))
            let reusedB4 = "01b400" + (try! NiuKqiCrypto.aes("aabbccdd223344556677889900aabbcc",
                                                             key: reusedKey, decrypt: false))
            if case .protocolError = reusedRandom.accept(
                reusedB4 + NiuKqiCrypto.checksum(reusedB4)) {
                check(true, "FX scoped handshake rejects reused fresh random")
            } else {
                check(false, "FX scoped handshake rejects reused fresh random")
            }
            func networkFrame(_ prefix: String, block: String) -> Data {
                let body = prefix + block
                return Data(NiuKqiCrypto.hexToBytes(body + NiuKqiCrypto.checksum(body)))
            }
            let zeros = String(repeating: "00", count: 16)
            let setup = NiuHotspot20.configure(ssid: "测试", password: "abcdefgh")
            check(setup?.frame.count == 40 && setup?.frame.suffix(6).dropLast().elementsEqual([12,0,0,1,0]) == true,
                  "hotspot UTF-8 length and iOS platform")
            let receipt = networkFrame("01b300", block: zeros)
            check(setup?.receive(networkFrame("01a102", block: zeros)) == nil &&
                  setup?.receive(receipt) == Data([1]) && setup?.receive(receipt) == nil, "single matching network ACK")
            var broken = receipt
            broken[19] ^= 1
            check(NiuHotspot20.configure(ssid: "test", password: "abcdefgh")?.receive(broken) == Data(), "reject corrupt ACK")
            let ordinaryQuery = try! NiuHotspot20.query(key: negotiated)
            let canQuery = try! NiuHotspot20.query(key: negotiated, canBus: true)
            let ordinaryCipher = try! NiuKqiCrypto.aes("100056" + String(repeating: "0", count: 26),
                                                        key: negotiated, decrypt: false)
            let canCipher = try! NiuKqiCrypto.aes("05002F" + String(repeating: "0", count: 26),
                                                   key: negotiated, decrypt: false)
            check(ordinaryQuery.frame == networkFrame("012100", block: ordinaryCipher) &&
                  canQuery.frame == networkFrame("012100", block: canCipher) &&
                  ordinaryQuery.frame != canQuery.frame,
                  "20 query uses ordinary or CAN field")
            let read = try NiuHotspot20.query(key: negotiated)
            let nw = "4e5700010a01010702020303" + String(repeating: "00", count: 4)
            let head = networkFrame("01a102", block: try NiuKqiCrypto.aes(nw, key: negotiated, decrypt: false))
            let padding = try NiuKqiCrypto.aes(zeros, key: negotiated, decrypt: false)
            let middle = networkFrame("018101", block: padding)
            let tail = networkFrame("018100", block: padding)
            let assembled = Data(NiuKqiCrypto.hexToBytes(nw + String(repeating: "00", count: 24)))
            check(read.receive(head) == nil && read.receive(middle + tail) == assembled, "ordered network status")
            let invalid = try NiuHotspot20.query(key: negotiated)
            check(invalid.receive(head + tail) == Data(), "reject missing network fragment")
            func packet21(_ hex: String) -> Data { Data(NiuKqiCrypto.hexToBytes(hex)) }
            do {
                let ordinary = NiuHotspot20.restartDashboard(canBus: false)
                let can = NiuHotspot20.restartDashboard(canBus: true)
                check(NiuHotspot20.restartDashboard(canBus: nil) == nil, "no implicit restart bus")
                check(ordinary?.frame == packet21("5aa500080243338533fc3396"), "ordinary restart")
                check(can?.frame == packet21("5aa5000a0238333e3333333f8c96"), "CAN restart")
                check(ordinary?.receive(packet21("5aa500049333c996")) == nil, "ignore AP acknowledgement")
                check(ordinary?.receive(packet21("5aa500")) == nil, "partial restart reply")
                check(ordinary?.receive(packet21("048233b896")) == Data([1]), "database write acknowledged")
                check(ordinary?.receive(packet21("5aa500048233b896")) == nil, "consume reply once")
                check(can?.receive(packet21("5aa50004c233f896")) == Data() &&
                    can?.result != .success, "restart exception")
                check(NiuHotspot20.restartDashboard(canBus: false)?
                    .receive(packet21("5aa5000482330096")) == Data(), "reject invalid checksum")
                check(NiuHotspot20.restartDashboard(canBus: false)?
                    .receive(packet21("5aa500048234b996")) == Data(), "reject nonzero restart reply")
            }
            func config21(_ available: Bool) -> NiuHotspot20? {
                NiuHotspot20.configure(ssid: "测试", password: "abcdefgh", protocolVersion: 21,
                                       protectedDataAvailable: available)
            }
            let setup21 = config21(true)
            let ap20 = NiuHotspot20.prepareDashboard(protocolVersion: 20, protectedDataAvailable: true)
            let ap21 = NiuHotspot20.prepareDashboard(protocolVersion: 21, protectedDataAvailable: true)
            let apFields = packet21("09000001000c000001000d00000100")
            check(ap20?.frame.dropFirst(7).dropLast() == apFields, "dashboard AP without credentials")
            check(ap21?.frame.dropFirst(5).dropLast(2).map { $0 &- 0x33 } == Array(apFields), "21 dashboard AP")
            check(ap21?.frame == packet21("5aa50012133c333334333f3333343340333334334696"), "NX AP start without credentials")
            check(ap21?.receive(packet21("5aa500049333c996")) == Data([1]), "NX AP accepted")
            let apPoll = try NiuHotspot20.query(key: negotiated, protocolVersion: 21, canBus: false)
            check(apPoll.frame == packet21("5aa50006014333890596"), "NX AP ordinary status query")
            let response = packet21("5aa5002b81818a5b34f3db34343535333333333333333333333333333333333333333333333333333333333333df96")
            check(apPoll.receive(response)?.prefix(10) == packet21("4e572801c0a801010202"), "NX AP fresh address and TCP status")
            check(NiuHotspot20.prepareDashboard(protocolVersion: 10, protectedDataAvailable: true) == nil, "unsupported AP")
            let vehicle20 = NiuHotspot20.configure(ssid: "测试", password: "abcdefgh", vehicleNetwork: true)
            check(vehicle20?.frame[11] == 4, "20 vehicle network mode")
            let busy20 = networkFrame("01f000", block: "09" + String(repeating: "00", count: 15))
            check(vehicle20?.receive(busy20) == Data() && vehicle20?.channelOccupied == true, "20 occupied")
            let vehicle21 = NiuHotspot20.configure(ssid: "测试", password: "abcdefgh", protocolVersion: 21,
                                                   protectedDataAvailable: true, vehicleNetwork: true)
            check(vehicle21?.frame == packet21("5aa50028133c333334373d33333919e8be1be2c83e33333b9495969798999a9b3f3333343340333334335b96"), "21 vehicle network mode")
            check(vehicle21?.receive(packet21("5aa50004d33c1296")) == Data() && vehicle21?.channelOccupied == true, "21 occupied")
            let invalidBusy = config21(true)
            check(invalidBusy?.receive(packet21("5aa50004d33c1396")) == Data() && invalidBusy?.channelOccupied == false, "bad checksum")
            let ack21 = packet21("5aa500049333c996")
            let state21 = packet21("5aa5002b81818a33343d34343a35353636333333333333333333333333333333333333333333333333333333336696")
            check(setup21?.frame == packet21("5aa50028133c333334343d33333919e8be1be2c83e33333b9495969798999a9b3f3333343340333334335896"), "21 iOS configuration")
            check(config21(false)?.frame == packet21("5aa50028133c333334343d33333919e8be1be2c83e33333b9495969798999a9b3f3333343340333334345996"), "21 phone unavailable")
            check(setup21?.receive(receipt) == nil && setup21?.receive(state21) == nil &&
                  setup21?.receive(ack21) == Data([1]) && setup21?.receive(ack21) == nil, "21 ACK isolation")
            for bad in [packet21("5aa50004d3330996"), packet21("5aa500049334ca96"), ack21 + ack21, ack21 + Data([0x96])] {
                check(config21(true)?.receive(bad) == Data(), "reject invalid 21 ACK")
            }
            check(config21(true)?.receive(Data(ack21.prefix(6))) == nil, "partial 21 ACK waits")
            let read21 = try NiuHotspot20.query(key: negotiated, protocolVersion: 21)
            let can21 = try NiuHotspot20.query(key: negotiated, protocolVersion: 21, canBus: true)
            check(read21.frame == packet21("5aa50006014333890596") && can21.frame == packet21("5aa5000601383362d396"), "21 status requests")
            check(read21.receive(ack21) == nil && read21.receive(state21) == assembled, "21 NW status")
            var corrupt21 = state21
            corrupt21[7] ^= 1
            for bad in [packet21("5aa50004c133f796"), corrupt21, state21 + ack21] {
                let transaction = try NiuHotspot20.query(key: negotiated, protocolVersion: 21)
                check(transaction.receive(bad) == Data() && transaction.receive(state21) == nil, "reject invalid 21 status")
            }
            for cut in 1..<ack21.count {
                let op = config21(true)!
                check(op.receive(Data(ack21.prefix(cut))) == nil, "21 ACK partial \(cut)")
                check(op.receive(Data(ack21.dropFirst(cut))) == Data([1]), "21 ACK completion \(cut)")
                check(op.receive(ack21) == nil, "21 ACK replay")
            }
            func resultFrame21(_ code: UInt8, _ value: UInt8) -> Data {
                let body: [UInt8] = [0x5a, 0xa5, 0, 4, code, value &+ 0x33]
                return Data(body + [body.reduce(UInt8(0), &+), 0x96])
            }
            for (frame, expected) in [
                (networkFrame("01b300", block: "05" + String(repeating: "00", count: 15)),
                 NiuHotspotResult.statusCode(5)),
                (resultFrame21(0x93, 5), NiuHotspotResult.statusCode(5)),
                (networkFrame("01f000", block: "09" + String(repeating: "00", count: 15)),
                 NiuHotspotResult.wifiOccupied),
                (resultFrame21(0xd3, 9), NiuHotspotResult.wifiOccupied),
                (networkFrame("01f000", block: "06" + String(repeating: "00", count: 15)),
                 NiuHotspotResult.bluetoothOccupied),
                (resultFrame21(0xd3, 6), NiuHotspotResult.bluetoothOccupied),
                (networkFrame("01f000", block: "07" + String(repeating: "00", count: 15)),
                 NiuHotspotResult.abnormalCode(7)),
                (resultFrame21(0xd3, 7), NiuHotspotResult.abnormalCode(7)),
            ] {
                let op = frame[4] == 0xd3 || frame[4] == 0x93
                    ? config21(true)! : NiuHotspot20.configure(ssid: "测试", password: "abcdefgh")!
                check(op.receive(frame) == Data() && op.result == expected && op.receive(frame) == nil,
                      "21/20 normal nonzero and abnormal result classification")
            }
            // Validated protocol-21 query business results (0xC1 09/06/other) must be
            // forwarded as query.result; query must not set write-only channelOccupied.
            for (value, expected) in [(UInt8(9), NiuHotspotResult.wifiOccupied),
                                      (UInt8(6), NiuHotspotResult.bluetoothOccupied),
                                      (UInt8(7), NiuHotspotResult.abnormalCode(7))] {
                let op = try NiuHotspot20.query(key: negotiated, protocolVersion: 21)
                check(op.receive(resultFrame21(0xc1, value)) == Data() &&
                      op.result == expected && !op.channelOccupied &&
                      op.receive(resultFrame21(0xc1, value)) == nil,
                      "21 query result \(value) forwarded without mistaking it for write occupancy/TCP heartbeat")
            }
            let corrupt20 = NiuHotspot20.configure(ssid: "测试", password: "abcdefgh")!
            var bad20 = networkFrame("01b300", block: "05" + String(repeating: "00", count: 15))
            bad20[19] ^= 1
            check(corrupt20.receive(bad20) == Data() && corrupt20.result == .rejected &&
                  corrupt20.receive(ack21) == nil, "20 checksum error closes transaction")
            let tinyAck = config21(true)!
            for (index, byte) in ack21.enumerated() {
                let reply = tinyAck.receive(Data([byte]))
                if index == ack21.count - 1 {
                    check(reply == Data([1]), "tiny 21 ACK completion")
                } else {
                    check(reply == nil, "tiny 21 ACK waits")
                }
            }
            check(tinyAck.receive(ack21) == nil, "tiny 21 ACK replay")
            for cut in 1..<state21.count {
                let op = try! NiuHotspot20.query(key: negotiated, protocolVersion: 21)
                check(op.receive(Data(state21.prefix(cut))) == nil, "21 state partial \(cut)")
                check(op.receive(Data(state21.dropFirst(cut))) == assembled, "21 state completion \(cut)")
                check(op.receive(state21) == nil, "21 state replay")
            }
            let tinyState = try! NiuHotspot20.query(key: negotiated, protocolVersion: 21)
            for (index, byte) in state21.enumerated() {
                let reply = tinyState.receive(Data([byte]))
                if index == state21.count - 1 {
                    check(reply == assembled, "tiny 21 state completion")
                } else {
                    check(reply == nil, "tiny 21 state waits")
                }
            }
            check(tinyState.receive(state21) == nil, "tiny 21 state replay")
            let busy21 = packet21("5aa50004d33c1296")
            for cut in 1..<busy21.count {
                let op = NiuHotspot20.configure(ssid: "测试", password: "abcdefgh", protocolVersion: 21,
                                               protectedDataAvailable: true, vehicleNetwork: true)!
                check(op.receive(Data(busy21.prefix(cut))) == nil, "21 busy partial \(cut)")
                check(op.receive(Data(busy21.dropFirst(cut))) == Data(), "21 busy completion \(cut)")
                check(op.channelOccupied && op.receive(busy21) == nil, "21 busy terminal \(cut)")
            }
            let error21 = packet21("5aa50004d3330996")
            let errorOp = config21(true)!
            check(errorOp.receive(Data(error21.prefix(3))) == nil &&
                  errorOp.receive(Data(error21.dropFirst(3))) == Data() &&
                  !errorOp.channelOccupied && errorOp.receive(error21) == nil, "21 fragmented error reply")
            let queryError21 = packet21("5aa50004c133f796")
            let ignored = config21(true)!
            check(ignored.receive(state21) == nil && ignored.receive(queryError21) == nil &&
                  ignored.receive(ack21) == Data([1]) && ignored.receive(ack21) == nil,
                  "21 unrelated notifications ignored before reply")
            let partial = config21(true)!
            check(partial.receive(Data(ack21.prefix(3))) == nil &&
                  partial.receive(state21) == Data() && partial.receive(ack21) == nil,
                  "21 partial then illegal continuation rejects transaction")
            let overlong21 = config21(true)!
            check(overlong21.receive(ack21 + Data(repeating: 0, count: 40)) == Data() &&
                  overlong21.receive(ack21) == nil, "21 overlong rejects")
            let wrongLength21 = config21(true)!
            check(wrongLength21.receive(packet21("5aa500059333c996")) == Data() &&
                  wrongLength21.receive(ack21) == nil, "21 wrong length rejects")
            let unknownOp = try! NiuHotspot20.query(key: negotiated, protocolVersion: 21)
            var unknownStatus = state21
            unknownStatus[5] &+= 1
            unknownStatus[6] &-= 1
            check(unknownOp.receive(Data(unknownStatus.prefix(12))) == nil &&
                  unknownOp.receive(Data(unknownStatus.dropFirst(12))) == Data() &&
                  unknownOp.receive(state21) == nil, "21 unknown status rejects after fragments")
            var mutatedChecksum = state21
            mutatedChecksum[9] &+= 1
            let checksumOp = try! NiuHotspot20.query(key: negotiated, protocolVersion: 21)
            check(checksumOp.receive(Data(mutatedChecksum.prefix(20))) == nil &&
                  checksumOp.receive(Data(mutatedChecksum.dropFirst(20))) == Data(),
                  "21 checksum error rejects after fragments")
            let firstTx = try! NiuHotspot20.query(key: negotiated, protocolVersion: 21)
            check(firstTx.receive(Data(state21.prefix(10))) == nil, "first transaction holds partial")
            let secondTx = try! NiuHotspot20.query(key: negotiated, protocolVersion: 21)
            check(secondTx.receive(state21) == assembled &&
                  firstTx.receive(Data(state21.dropFirst(10))) == assembled,
                  "21 partial buffers stay isolated")
            // FX Pro 2025 phone-hotspot compatibility wire vectors.
            let fxConfig = NiuHotspot20.configureFXPhone(ssid: "测试", password: "abcdefgh")
            check(fxConfig?.frame == packet21("5aa50023133c333334343f333334343d33333919e8be1be2c83e33333b9495969798999a9b4796"),
                  "compat phone setup exact 0x13 TLV order/length/checksum")
            check(fxConfig?.protocolVersion == 21 && fxConfig?.fxPhoneCompatibility == true &&
                  fxConfig?.isQuery == false, "compat setup always uses 5A A5 protocol 21")
            check(NiuHotspot20.configureFXPhone(ssid: "test", password: "short") == nil &&
                  NiuHotspot20.configureFXPhone(ssid: String(repeating: "a", count: 33),
                                                 password: "abcdefgh") == nil &&
                  NiuHotspot20.configureFXPhone(ssid: "test\u{0}", password: "abcdefgh") == nil,
                  "compat setup keeps SSID/password validation")
            let fxSetup = NiuHotspot20.configureFXPhone(ssid: "测试", password: "abcdefgh")!
            check(fxSetup.receive(busy21) == Data() && fxSetup.channelOccupied &&
                  fxSetup.result == .wifiOccupied, "compat setup rejects occupied channel")
            let fxSetup2 = NiuHotspot20.configureFXPhone(ssid: "测试", password: "abcdefgh")!
            check(fxSetup2.receive(ack21) == Data([1]) && fxSetup2.result == .success &&
                  fxSetup2.receive(ack21) == nil, "compat setup requires explicit 0x93 success ACK")
            let fxQuery = NiuHotspot20.queryFXPhone()
            check(fxQuery.frame == packet21("5aa50006014333890596") &&
                  fxQuery.protocolVersion == 21 && fxQuery.fxPhoneCompatibility == true &&
                  fxQuery.isQuery == true, "compat projection query fixed ordinary field")
            check(fxQuery.receive(state21) == assembled, "compat query accepts 40-byte NW status")
            for shift in [UInt8(0), UInt8(0x33)] {
                let text = Array("host=172.20.10.2:11119".utf8).map { $0 &+ shift }
                var frame = Data([0x5a, 0xa5, 0, UInt8(text.count + 3), 0x81] + text)
                let sum = frame.reduce(UInt8(0), &+)
                frame.append(sum)
                frame.append(0x96)
                let poll = NiuHotspot20.queryFXPhone()
                let field = Data([0x4e, 0x57, 0, 1, 172, 20, 10, 2] + [UInt8](repeating: 0, count: 32))
                check(poll.receive(frame) == field, "phone hotspot text host has no synthetic status flags")
            }
            check(NiuHotspot20.fxPreparationSpacing == 0.2 &&
                  NiuHotspot20.fxStatusPollInterval == 1 &&
                  NiuHotspot20.fxStatusPollBudget == 18, "compat timing constants")
            let prep = NiuHotspot20.fxPreparationFrames()
            check(prep == [
                packet21("5aa5000a027333829e49aaf8bc96"),
                packet21("5aa5000901773338743350e296"),
                packet21("5aa500180173338073343c74333b43333343333943333a43333fc096"),
                packet21("5aa500180173338073343c74333b43333343333943333a43333fc096"),
            ], "compat read-only preparation query vectors/lengths")
            check(prep.count == 4 && prep[2] == prep[3],
                  "compat preparation repeats the final read-only frame exactly twice")
            check(prep.count == 4 && prep.allSatisfy { $0.prefix(2) == Data([0x5a, 0xa5]) } &&
                  prep.allSatisfy { $0.prefix(3) != Data([0x01, 0x05, 0x00]) },
                  "NX/legacy keeps four-query path without FX status frames")
            let fxStatusKey = "000102030405060708090a0b0c0d0e0f"
            let fxPrepared = NiuHotspot20.fxPro2025PreparationFrames(sessionKey: fxStatusKey, now: 1700000000)
            check(fxPrepared == [
                packet21("0105009e98b116ae651b655a58a6476a046f889a"),
                packet21("5aa5000a0273338298862433a896"),
                packet21("010500be95528ed397feca0f00ced8058d19ad78"),
                prep[1],
                prep[2],
                prep[3],
            ], "FX Pro 2025 six-step preparation exact order/vectors/timestamp sync")
            let fxNextSecond = NiuHotspot20.fxPro2025PreparationFrames(
                sessionKey: fxStatusKey, now: 1700000001)
            check(fxNextSecond?.count == 6 && fxNextSecond?[1] != fxPrepared?[1],
                  "FX Pro 2025 preparation timestamp regenerates for the next second")
            let maxPrepNow = Int(UInt32.max) - 60
            let fxBoundary = NiuHotspot20.fxPro2025PreparationFrames(
                sessionKey: fxStatusKey, now: maxPrepNow)
            check(fxBoundary?.count == 6,
                  "FX Pro 2025 preparation accepts the maximum safe timestamp boundary")
            check(NiuHotspot20.fxPro2025PreparationFrames(
                      sessionKey: fxStatusKey, now: maxPrepNow + 1) == nil &&
                  NiuHotspot20.fxPro2025PreparationFrames(
                      sessionKey: fxStatusKey, now: Int(UInt32.max)) == nil,
                  "FX Pro 2025 preparation rejects timestamp overflow without trapping")
            check(NiuHotspot20.fxPro2025PreparationFrames(sessionKey: "bad", now: 1700000000) == nil &&
                  NiuHotspot20.fxPro2025PreparationFrames(sessionKey: "", now: 1700000000) == nil &&
                  NiuHotspot20.fxPro2025PreparationFrames(
                      sessionKey: "000102030405060708090a0b0c0d0e0z", now: 1700000000) == nil &&
                  NiuHotspot20.fxPro2025PreparationFrames(
                      sessionKey: String(repeating: "é", count: 16), now: 1700000000) == nil &&
                  NiuHotspot20.fxPro2025PreparationFrames(sessionKey: fxStatusKey, now: -1) == nil,
                  "FX status preparation fails closed on invalid nonhex/multibyte key or time")
            let challengeKey = "0123456789abcdef"
            let challengePlain = "11223344556677889900aabbccddeeff"
            let challengeCipher = try! NiuKqiCrypto.aes(challengePlain, key: challengeKey, decrypt: false)
            let challengeBody = "012500" + challengeCipher
            let challenge = packet21(challengeBody + NiuKqiCrypto.checksum(challengeBody))
            let challengeTransaction = challenge
            let echoPlain = "11223344" + String(repeating: "00", count: 12)
            let echoCipher = try! NiuKqiCrypto.aes(echoPlain, key: challengeKey, decrypt: false)
            let echoBody = "01a500" + echoCipher
            let expectedEcho = packet21(echoBody + NiuKqiCrypto.checksum(echoBody))
            check(challenge == packet21("012500859cd2dd184f0f4269fd3930a814e8f91a") &&
                  expectedEcho == packet21("01a500b519c159d8eadf4ecc466324851b94b3fd"),
                  "secondary challenge dense key vector")
            check(NiuHotspotSecondaryChallenge.isValidChallenge(challenge) &&
                  NiuHotspotSecondaryChallenge.reply(to: challenge, sessionKey: challengeKey) == expectedEcho &&
                  expectedEcho.count == 20, "secondary 01 25 echoes first four plaintext bytes")
            check(NiuHotspotSecondaryChallenge.reply(to: challenge, sessionKey: nil) == nil &&
                  NiuHotspotSecondaryChallenge.reply(to: challenge, sessionKey: "bad") == nil,
                  "secondary challenge rejects missing/invalid session key")
            var badChallenge = challenge
            badChallenge[19] ^= 1
            check(!NiuHotspotSecondaryChallenge.isValidChallenge(badChallenge) &&
                  NiuHotspotSecondaryChallenge.reply(to: badChallenge, sessionKey: challengeKey) == nil &&
                  NiuHotspotSecondaryChallenge.reply(to: Data(challenge.dropLast()), sessionKey: challengeKey) == nil,
                  "secondary challenge rejects bad checksum/length")
            var gate = NiuHotspotChallengeGate()
            let secondPlain = "a1b2c3d4eeff00112233445566778899"
            let secondCipher = try! NiuKqiCrypto.aes(secondPlain, key: challengeKey, decrypt: false)
            let secondBody = "012500" + secondCipher
            let secondChallenge = packet21(secondBody + NiuKqiCrypto.checksum(secondBody))
            check(gate.record(challenge) && !gate.record(challenge) && !gate.isLimitReached &&
                  gate.record(secondChallenge) && gate.isLimitReached && !gate.record(Data([1])),
                  "challenge gate allows two distinct valid challenges, rejects duplicate/extra")
            gate.reset()
            check(!gate.isLimitReached && gate.accepted.isEmpty && gate.record(challenge),
                  "challenge gate resets per new attempt")
            let timing = NiuHotspotChallengeTiming(credentialCompletedAt: 100)
            check(abs(timing.challengeDeadline - 100.2) < 1e-9 &&
                  abs(timing.settleDeadline - 100.4) < 1e-9 &&
                  abs(NiuHotspotChallengeTiming.totalDelay - 0.4) < 1e-9,
                  "FX Pro 2025 timing holds challenges 200ms and settles at 400ms")
            check(!timing.canReleaseChallenge(at: timing.challengeDeadline.nextDown) &&
                  timing.canReleaseChallenge(at: timing.challengeDeadline) &&
                  timing.canReleaseChallenge(at: timing.challengeDeadline + 0.001) &&
                  !timing.canFinishSuccess(at: timing.settleDeadline.nextDown) &&
                  timing.canFinishSuccess(at: timing.settleDeadline) &&
                  timing.canFinishSuccess(at: timing.settleDeadline + 0.001),
                  "timing boundaries release at 200ms and finish at 400ms")
            check(timing.challengeDelayRemaining(at: 100) > 0.199 &&
                  timing.challengeDelayRemaining(at: timing.challengeDeadline) == 0 &&
                  timing.challengeDelayRemaining(at: timing.settleDeadline) == 0 &&
                  timing.settleDelayRemaining(at: 100) > 0.399 &&
                  timing.settleDelayRemaining(at: timing.challengeDeadline) > 0.199 &&
                  timing.settleDelayRemaining(at: timing.settleDeadline) == 0,
                  "timing remaining delays clamp to zero at deadlines")
            var scheduleTiming = timing
            let firstGeneration = scheduleTiming.nextScheduleGeneration()
            check(scheduleTiming.isCurrent(schedule: firstGeneration),
                  "first timing schedule generation is current")
            let duplicateGeneration = scheduleTiming.nextScheduleGeneration()
            check(duplicateGeneration != firstGeneration &&
                  !scheduleTiming.isCurrent(schedule: firstGeneration) &&
                  scheduleTiming.isCurrent(schedule: duplicateGeneration),
                  "duplicate timing schedule invalidates the older generation")
            scheduleTiming.invalidateSchedules()
            check(!scheduleTiming.isCurrent(schedule: duplicateGeneration),
                  "cancelled timing schedule generation is stale")
            check(scheduleTiming.challengeDeadline == timing.challengeDeadline &&
                  scheduleTiming.settleDeadline == timing.settleDeadline,
                  "rescheduling keeps request-bound deadlines fixed")
            let nextTiming = NiuHotspotChallengeTiming(credentialCompletedAt: 100.05)
            check(!nextTiming.canFinishSuccess(at: timing.settleDeadline) &&
                  nextTiming.settleDeadline > timing.settleDeadline,
                  "later credential completion keeps its own 400ms settle deadline")
            let partialOp = NiuHotspot20.configureFXPhone(ssid: "测试", password: "abcdefgh")!
            check(!partialOp.hasPartialResponse && partialOp.receive(Data(ack21.prefix(4))) == nil &&
                  partialOp.hasPartialResponse, "partial ACK is tracked before timeout")
            check(partialOp.receive(Data(ack21.dropFirst(4))) == Data([1]) && partialOp.result == .success,
                  "partial ACK resumes to explicit success")
            func setupStatusFrame(_ code: UInt8, value: UInt8) -> Data {
                var bytes: [UInt8] = [0x5a, 0xa5, 0, 4, code, value &+ 0x33]
                bytes.append(bytes.reduce(UInt8(0), &+))
                bytes.append(0x96)
                return Data(bytes)
            }
            // Generalized phone-hotspot early observation settle policy.
            check(NiuHotspotCredentialSettlePolicy.noAckSettleDelay == 0.4,
                  "missing-ACK observation settle uses 400ms")
            let settleBase = 100.0
            let settleAt = settleBase + NiuHotspotCredentialSettlePolicy.noAckSettleDelay
            check(NiuHotspotCredentialSettlePolicy.decision(
                now: settleAt.nextDown, credentialCompletedAt: settleBase,
                writeState: .confirmed, replyAbsent: true, malformed: false,
                hasPartialResponse: false, pendingChallengeCount: 0, writeInFlight: false,
                attemptValid: true) == .wait &&
                  NiuHotspotCredentialSettlePolicy.decision(
                    now: settleAt, credentialCompletedAt: settleBase,
                    writeState: .confirmed, replyAbsent: true, malformed: false,
                    hasPartialResponse: false, pendingChallengeCount: 0, writeInFlight: false,
                    attemptValid: true) == .observing,
                  "clean confirmed credential write enters observing at 400ms, not 3.2s")
            check(NiuHotspotCredentialSettlePolicy.decision(
                now: 200, credentialCompletedAt: 100,
                writeState: .enqueuedWithoutResponse, replyAbsent: true, malformed: false,
                hasPartialResponse: false, pendingChallengeCount: 0, writeInFlight: false,
                attemptValid: true) == .wait &&
                  NiuHotspotCredentialSettlePolicy.decision(
                    now: 200, credentialCompletedAt: 100,
                    writeState: .pending, replyAbsent: true, malformed: false,
                    hasPartialResponse: false, pendingChallengeCount: 0, writeInFlight: false,
                    attemptValid: true) == .wait,
                  "without-response enqueue and pending write never fabricate confirmed success")
            check(NiuHotspotCredentialSettlePolicy.decision(
                now: 200, credentialCompletedAt: 100,
                writeState: .confirmed, replyAbsent: false, malformed: false,
                hasPartialResponse: false, pendingChallengeCount: 0, writeInFlight: false,
                attemptValid: true) == .wait &&
                  NiuHotspotCredentialSettlePolicy.decision(
                    now: 200, credentialCompletedAt: 100,
                    writeState: .confirmed, replyAbsent: true, malformed: true,
                    hasPartialResponse: false, pendingChallengeCount: 0, writeInFlight: false,
                    attemptValid: true) == .wait &&
                  NiuHotspotCredentialSettlePolicy.decision(
                    now: 200, credentialCompletedAt: 100,
                    writeState: .confirmed, replyAbsent: true, malformed: false,
                    hasPartialResponse: true, pendingChallengeCount: 0, writeInFlight: false,
                    attemptValid: true) == .wait &&
                  NiuHotspotCredentialSettlePolicy.decision(
                    now: 200, credentialCompletedAt: 100,
                    writeState: .confirmed, replyAbsent: true, malformed: false,
                    hasPartialResponse: false, pendingChallengeCount: 1, writeInFlight: false,
                    attemptValid: true) == .wait &&
                  NiuHotspotCredentialSettlePolicy.decision(
                    now: 200, credentialCompletedAt: 100,
                    writeState: .confirmed, replyAbsent: true, malformed: false,
                    hasPartialResponse: false, pendingChallengeCount: 0, writeInFlight: true,
                    attemptValid: true) == .wait &&
                  NiuHotspotCredentialSettlePolicy.decision(
                    now: 200, credentialCompletedAt: 100,
                    writeState: .confirmed, replyAbsent: true, malformed: false,
                    hasPartialResponse: false, pendingChallengeCount: 0, writeInFlight: false,
                    attemptValid: false) == .invalid,
                  "dirty/partial/challenge/invalid sessions never enter early observation")

            // Lossless demultiplexer: all header split points, continuations
            // beginning with 0x5A, and separate 01 25 challenges.
            var demux = NiuHotspotObservationDemultiplexer()
            // NX Pro #752 and #1392: valid unsolicited notifications before a poll reply.
            func fieldNotice(_ payload: [UInt8]) -> Data {
                var frame = Data([0x5a, 0xa5, 0, UInt8(payload.count + 3), 0x02])
                frame.append(contentsOf: payload.map { $0 &+ 0x33 })
                frame.append(frame.reduce(UInt8(0), &+))
                frame.append(0x96)
                return frame
            }
            for ready in [false, true] {
                var field: [UInt8] = [0x10, 0, 0x56, 0x4e, 0x57, 40, 1]
                field += ready ? [192, 168, 83, 44, 2, 2] : [0, 0, 0, 0, 2, 0]
                field += [UInt8](repeating: 0, count: 30)
                let notice = fieldNotice(field)
                for split in 1..<notice.count {
                    demux.reset()
                    check(demux.consume(Data(notice.prefix(split))).isEmpty &&
                          demux.consume(Data(notice.dropFirst(split)) + state21) ==
                            [.projectionNotice, .status(state21)] && demux.isIdle,
                          "NX Pro split notification preserves the actual poll response")
                }
                check(demux.consume(notice + busy21) == [.projectionNotice, .setup(busy21)],
                      "NX Pro announcement cannot hide a genuine busy reply")
                var corrupt = notice
                corrupt[corrupt.endIndex - 2] ^= 1
                check(demux.consume(corrupt) == [.malformed], "damaged announcement rejected")
            }
            let otherNotice = fieldNotice([0x44, 0, 5, 4, 0, 0, 0])
            check(demux.consume(resultFrame21(0x82, 0) + otherNotice + state21) == [.status(state21)],
                  "unrelated write ACK and field notification leave the poll intact")
            for split in 1...5 {
                demux.reset()
                let prefix = Data(state21.prefix(split))
                let rest = Data(state21.dropFirst(split))
                let firstEvents = demux.consume(prefix)
                check(firstEvents.isEmpty && !demux.isIdle,
                      "split status header \(split) is buffered without loss")
                check(demux.consume(rest) == [.status(state21)] && demux.isIdle,
                      "split status header \(split) is forwarded intact")
            }
            demux.reset()
            var continuationFrame = Data([0x5a, 0xa5, 0, 43, 0x81])
            var continuationPayload = [UInt8](repeating: 0x33, count: 40)
            continuationPayload[10] = 0x5a
            continuationFrame.append(contentsOf: continuationPayload)
            continuationFrame.append(continuationFrame.reduce(UInt8(0), &+))
            continuationFrame.append(0x96)
            let continuationPrefix = Data(continuationFrame.prefix(15))
            let continuationRest = Data(continuationFrame.dropFirst(15))
            check(demux.consume(continuationPrefix).isEmpty &&
                  demux.consume(continuationRest) == [.status(continuationFrame)],
                  "status continuation beginning with 0x5A is not stolen")
            demux.reset()
            check(demux.consume(challengeTransaction) == [.challenge(challengeTransaction)] &&
                  demux.isIdle && !demux.hasPendingSetupCandidate,
                  "0125 challenge is separated from setup/status frames")
            demux.reset()
            check(demux.consume(state21 + busy21) == [.status(state21), .setup(busy21)],
                  "consecutive status and setup frames are both preserved")
            for split in 1...5 {
                demux.reset()
                check(demux.consume(Data(ack21.prefix(split))).isEmpty &&
                      demux.hasPendingSetupCandidate,
                      "partial setup \(split) is monitored before start")
                check(demux.consume(Data(ack21.dropFirst(split))) == [.setup(ack21)] &&
                      !demux.hasPendingSetupCandidate && demux.isIdle,
                      "partial setup \(split) resolves without loss")
            }
            demux.reset()
            let negativeQueryStatus = setupStatusFrame(0xc1, value: 9)
            check(demux.consume(Data(negativeQueryStatus.prefix(5))) == [] &&
                  demux.consume(Data(negativeQueryStatus.dropFirst(5))) == [.status(negativeQueryStatus)],
                  "negative 0xc1 poll status is distinguished and forwarded")
            demux.reset()
            check(demux.consume(Data([0x5a, 0xa5, 0x00, 0x05, 0x93]))
                  == [.malformed] && demux.isIdle,
                  "malformed late setup header invalidates pending setup")
            demux.reset()
            check(demux.consume(Data(ack21.prefix(4))).isEmpty &&
                  demux.consume(state21).contains(.malformed),
                  "interleaved status with partial setup is rejected as malformed")

            // Late setup-response monitor after read-only polling starts.
            var lateTracker = NiuHotspotSetupResponseTracker()
            check(lateTracker.consume(ack21) == .acknowledged &&
                  lateTracker.consume(busy21) == .invalidated(.wifiOccupied),
                  "late rejection after a successful ACK is still tracked")
            lateTracker.reset()
            check(lateTracker.consume(Data(ack21.prefix(4))) == .partial &&
                  lateTracker.consume(Data(ack21.dropFirst(4))) == .acknowledged,
                  "late fragmented setup ACK is reassembled across reads")
            lateTracker.reset()
            check(lateTracker.consume(state21) == .none &&
                  lateTracker.consume(Data(state21.prefix(10))) == .none &&
                  lateTracker.consume(Data(state21.dropFirst(10))) == .none &&
                  lateTracker.consume(challengeTransaction) == .none,
                  "query responses and 01 25 challenges do not poison late setup monitoring")
            check(lateTracker.consume(setupStatusFrame(0x93, value: 5))
                    == .invalidated(.statusCode(5)) &&
                  lateTracker.consume(ack21) == .none,
                  "late unknown 0x93 status invalidates and stays terminal")
            lateTracker.reset()
            check(lateTracker.consume(busy21) == .invalidated(.wifiOccupied),
                  "late busy 0xD3 Wi-Fi occupancy invalidates observation")
            lateTracker.reset()
            check(lateTracker.consume(setupStatusFrame(0xd3, value: 6))
                    == .invalidated(.bluetoothOccupied),
                  "late busy 0xD3 Bluetooth occupancy invalidates observation")
            lateTracker.reset()
            check(lateTracker.consume(setupStatusFrame(0xd3, value: 7))
                    == .invalidated(.abnormalCode(7)),
                  "late abnormal 0xD3 status invalidates observation")
            lateTracker.reset()
            var malformedLength = ack21
            malformedLength[3] = 5
            check(lateTracker.consume(malformedLength) == .invalidated(.malformed),
                  "late malformed setup length invalidates observation")
            lateTracker.reset()
            var malformedChecksum = ack21
            malformedChecksum[6] ^= 0x01
            check(lateTracker.consume(Data(malformedChecksum.prefix(4))) == .partial &&
                  lateTracker.consume(Data(malformedChecksum.dropFirst(4)))
                    == .invalidated(.malformed),
                  "late partial setup response with bad checksum invalidates observation")
            lateTracker.reset()
            var overlong = Data([0x5a, 0xa5, 0, 4])
            overlong.append(Data(repeating: 0x33, count: 44))
            check(lateTracker.consume(overlong) == .invalidated(.malformed) &&
                  lateTracker.consume(ack21) == .none,
                  "late overlong/malformed setup traffic invalidates observation")
            lateTracker.reset()
            check(lateTracker.consume(ack21) == .acknowledged,
                  "late tracker resets cleanly after invalidation")
            let channel = NiuWindPhotoChannel(context: wind, mtu: 512, key: negotiated)
            check(NiuWindPhotoChannel.payloadLimit(mtu: 512, observed: 509, userLimit: 501) == 501 &&
                  NiuWindPhotoChannel.payloadLimit(mtu: 512, observed: 509, userLimit: 300) == 300 &&
                  NiuWindPhotoChannel.payloadLimit(mtu: 512, observed: 182, userLimit: 501) == 174,
                  "wind channel respects negotiated and configured write limits")
            guard let windModule = channel else { fatalError("missing wind module") }
            let startupProvider = NiuBLEAuthorizedNavigationModuleProvider(context: wind, module: windModule)
            var preparationFrames = [Data]()
            var writeDone: ((Bool) -> Void)?
            startupProvider.bindPhotoPreparation { frame, done in
                preparationFrames.append(frame)
                writeDone = done
            }
            func setupReply(_ op: UInt8) -> Data {
                var reply = Data([1, op, 0] + [UInt8](repeating: 0, count: 16))
                reply.append(reply.reduce(UInt8(0), &+))
                return reply
            }
            check(startupProvider.pollPhotoPreparation() != nil && preparationFrames.count == 1 &&
                  preparationFrames[0][1] == 0x22, "first image requests navigation entry")
            startupProvider.receiveNavigationNotification(setupReply(0xA1))
            startupProvider.receiveNavigationNotification(setupReply(0xA2))
            check(startupProvider.pollPhotoPreparation() != nil && preparationFrames.count == 1,
                  "early entry response waits for system write completion")
            writeDone?(true)
            check(startupProvider.pollPhotoPreparation() != nil && preparationFrames.count == 2 &&
                  preparationFrames[1][1] == 0x21, "read status after navigation entry")
            writeDone?(true)
            var badStatus = setupReply(0xA1)
            badStatus[19] ^= 1
            startupProvider.receiveNavigationNotification(badStatus)
            startupProvider.receiveNavigationNotification(setupReply(0x82))
            check(startupProvider.pollPhotoPreparation() != nil, "ignore invalid or unrelated responses")
            startupProvider.receiveNavigationNotification(setupReply(0xA1))
            check(startupProvider.pollPhotoPreparation() == nil && startupProvider.preparePhoto() &&
                  preparationFrames.count == 2, "one setup per session before start and metadata")
            let block = Data(repeating: 0x11, count: 16)
            let protectedBlock = try channel?.protectNavigationControlPayload(block)
            let decoded = try channel?.unprotectNavigationControlReplyPayload(protectedBlock ?? Data())
            check(decoded == block && protectedBlock != block, "bound photo session round trip")
            channel?.endAuthorizedNavigationModule()
            let ended = try channel?.protectNavigationControlPayload(block)
            check(ended == nil && channel?.isReady == false, "ended photo session never reused")
            check(NiuWindPhotoChannel(context: wind, mtu: 0, key: "invalid") == nil, "missing MTU and key rejected")
            let paceSuite = "local.photo.pacing." + UUID().uuidString
            if let store = UserDefaults(suiteName: paceSuite) {
                defer { store.removePersistentDomain(forName: paceSuite) }
                check(NiuPhotoField.sizePresets == [4096, 6144, 9216], "photo size presets")
                for bytes in NiuPhotoField.sizePresets + [1024, 3500, 5487] {
                    store.set(bytes, forKey: NiuPhotoField.limit.key)
                    check(NiuPhotoField.profile(store).maximumFileBytes == bytes, "photo cap applied")
                }
                let field = NiuPhotoField.interval
                check(field.read(store) == 300, "missing interval uses model default")
                for ms in [0, 1, 100, 299, 60000] {
                    store.set(ms, forKey: field.key)
                    check(field.read(store) == ms, "explicit local interval")
                }
                store.set(-1, forKey: field.key)
                check(field.read(store) == 300, "negative interval rejected")
                check(NiuPhotoField.delay(chunks: 9, minimum: 0, adaptive: false) == 0, "no added delay")
                for model in NiuPhotoModel.allCases {
                    let canvas = NiuPhotoCanvas.sourceSize(for: model, defaults: store)
                    check(canvas.width == 736 && canvas.height == 544, "photo canvas default 736x544")
                }
                store.set(480, forKey: "niu.photo.nxtSport.width")
                store.set(272, forKey: "niu.photo.nxtSport.height")
                let nxtSportCanvas = NiuPhotoCanvas.sourceSize(for: .nxtSport, defaults: store)
                let fxtSportCanvas = NiuPhotoCanvas.sourceSize(for: .fxtSport, defaults: store)
                check(nxtSportCanvas.width == 960 && nxtSportCanvas.height == 544 &&
                      fxtSportCanvas.width == 736 && fxtSportCanvas.height == 544,
                      "NXT Sport custom size is independent of FXT Sport")
                store.set(480, forKey: "niu.photo.wind.width")
                store.set(272, forKey: "niu.photo.wind.height")
                let windCanvas = NiuPhotoCanvas.sourceSize(for: .wind, defaults: store)
                let untouchedPlayCanvas = NiuPhotoCanvas.sourceSize(for: .play, defaults: store)
                check(windCanvas.width == 960 && windCanvas.height == 544 &&
                      untouchedPlayCanvas.width == 736 && untouchedPlayCanvas.height == 544,
                      "photo canvas follows wind custom ratio")
                store.set(272, forKey: "niu.photo.play.width")
                store.set(480, forKey: "niu.photo.play.height")
                let playCanvas = NiuPhotoCanvas.sourceSize(for: .play, defaults: store)
                check(playCanvas.width == 544 && playCanvas.height == 960,
                      "photo canvas follows play custom ratio")
                store.set(1024, forKey: "niu.photo.wind.width")
                store.set(64, forKey: "niu.photo.wind.height")
                let wideCanvas = NiuPhotoCanvas.sourceSize(for: .wind, defaults: store)
                check(wideCanvas.width == 960 && wideCanvas.height == 320,
                      "photo canvas keeps 320 floor on wide custom dimensions")
                store.set(64, forKey: "niu.photo.play.width")
                store.set(1024, forKey: "niu.photo.play.height")
                let tallCanvas = NiuPhotoCanvas.sourceSize(for: .play, defaults: store)
                check(tallCanvas.width == 320 && tallCanvas.height == 960,
                      "photo canvas keeps 320 floor on tall custom dimensions")
            } else { check(false, "local pacing store") }
            let mtSport = NiuPhotoModel.mtSport2026
            check(NiuPhotoModel.allCases == [.wind, .fxWind, .nxWindPlus, .fxWindPlus, .mtSport2026, .nlCiti2025, .nltCiti2025, .nstSport2025, .nstCiti2026, .fsCiti2026, .fxtSport, .nxtSport, .play, .nxt2Citi2026, .nxt2Sport2026, .nxMarathon2026] &&
                  NiuPhotoModel.allCases.filter { $0.needsVerification } == [.fxWind, .nxWindPlus, .fxWindPlus, .nlCiti2025, .nstCiti2026, .fsCiti2026, .nxtSport, .nxt2Citi2026, .nxt2Sport2026, .nxMarathon2026],
                  "BLE preset order and verification")
            check(NiuPhotoModel.wind.title == "小牛 NX 风速 2026 4.3 寸", "NX Wind preset title")
            let fxWind = NiuPhotoModel.fxWind
            check(fxWind.title == "小牛 FX 风速 2026 4.3 寸" &&
                  fxWind.rawValue != NiuPhotoModel.wind.rawValue &&
                  fxWind.repeatsByDefault == NiuPhotoModel.wind.repeatsByDefault &&
                  NiuPhotoField.allCases.allSatisfy { fxWind.initial($0) == NiuPhotoModel.wind.initial($0) },
                  "FX Wind uses NX Wind defaults with separate storage")
            let plusModels: [(NiuPhotoModel, String)] = [
                (.nxWindPlus, "小牛 NX 风速 Plus 2026 4.3 寸"),
                (.fxWindPlus, "小牛 FX 风速 Plus 2026 4.3 寸"),
            ]
            for (model, title) in plusModels {
                check(model.title == title &&
                      model.rawValue != NiuPhotoModel.wind.rawValue &&
                      model.rawValue != NiuPhotoModel.fxWind.rawValue &&
                      model.rawValue != NiuPhotoModel.play.rawValue &&
                      model.isExplicitlyUnverified && model.needsVerification &&
                      model.showsVerificationBadge && model.verificationBadgeLabel == "未验证" &&
                      model.repeatsByDefault &&
                      model.initial(.width) == 345 && model.initial(.height) == 255 &&
                      model.initial(.first) == 50 && model.initial(.next) == 30 &&
                      model.initial(.interval) == 300 && model.initial(.payload) == 501 &&
                      model.initial(.group) == 30 && model.initial(.limit) == 3500 &&
                      !NiuBLEPlayCompatSchedule.supports(model: model, protocolVersion: 20) &&
                      !NiuBLEV21SlowSchedule.supports(model: model, protocolVersion: 21),
                      "Plus model \(title) has Play-like v20 defaults and explicit unverified label")
                check(model.rawValue == (model == .nxWindPlus ? "nxWindPlus" : "fxWindPlus"),
                      "Plus model \(title) uses stable raw value for separate storage")
            }
            check(NiuPhotoModel.wind.needsVerification == false &&
                  !NiuPhotoModel.wind.showsVerificationBadge &&
                  NiuPhotoModel.fxWind.needsVerification &&
                  NiuPhotoModel.fxWind.showsVerificationBadge &&
                  !NiuPhotoModel.play.needsVerification &&
                  !NiuPhotoModel.play.showsVerificationBadge &&
                  NiuPhotoModel.nxt2Citi2026.verificationBadgeLabel == "未验证" &&
                  NiuPhotoModel.nxtSport.verificationBadgeLabel == "未验证",
                  "FX Wind is pending while NX Wind and Play are verified")
            let plusSuite = "local.photo.plus." + UUID().uuidString
            if let plusStore = UserDefaults(suiteName: plusSuite) {
                defer { plusStore.removePersistentDomain(forName: plusSuite) }
                plusStore.set(3600, forKey: "niu.photo.nxWindPlus.limit")
                plusStore.set(70, forKey: "niu.photo.fxWindPlus.first")
                check(NiuPhotoField.limit.read(for: .nxWindPlus, defaults: plusStore) == 3600 &&
                      NiuPhotoField.limit.read(for: .fxWindPlus, defaults: plusStore) == 3500 &&
                      NiuPhotoField.limit.read(for: .play, defaults: plusStore) == 3500 &&
                      NiuPhotoField.first.read(for: .nxWindPlus, defaults: plusStore) == 50 &&
                      NiuPhotoField.first.read(for: .fxWindPlus, defaults: plusStore) == 70,
                      "NX/FX Wind Plus persist independently from each other, Play and ordinary wind")
                plusStore.removeObject(forKey: "niu.photo.nxWindPlus.limit")
                check(NiuPhotoField.limit.read(for: .nxWindPlus, defaults: plusStore) == 3500,
                      "Plus model falls back to its own 3500B default")
            } else { check(false, "local Plus model store") }
            check(NiuPhotoModel.fxtSport.title == "小牛 FXT Sport 2025 5 寸", "FXT Sport preset title")
            let nxtSport = NiuPhotoModel.nxtSport
            check(nxtSport.title == "小牛 NXT Sport 2025 5 寸" &&
                  nxtSport.repeatsByDefault && nxtSport.initial(.first) == 50 &&
                  nxtSport.initial(.next) == 30 && nxtSport.initial(.limit) == 9216 &&
                  NiuPhotoField.allCases.allSatisfy { nxtSport.initial($0) == NiuPhotoModel.fxtSport.initial($0) },
                  "NXT Sport shares FXT Sport BLE photo defaults")
            check(NiuPhotoModel.allCases.allSatisfy {
                $0.initial(.width) == 345 && $0.initial(.height) == 255 &&
                    $0.initial(.interval) == 300
            }, "common BLE image size and interval")
            check(mtSport.title == "小牛 MT Sport 2026 4.3 寸" &&
                  mtSport.initial(.width) == 345 && mtSport.initial(.height) == 255 &&
                  mtSport.initial(.first) == 50 && mtSport.initial(.next) == 70 &&
                  mtSport.initial(.interval) == 300 && mtSport.repeatsByDefault &&
                  mtSport.initial(.payload) == 501 && mtSport.initial(.limit) == 9216,
                  "MT Sport 2026 BLE photo defaults")
            check(NiuPhotoModel.nstCiti2026.title == "小牛 NST Citi 2026 4.3 寸" &&
                  NiuPhotoModel.nstCiti2026.needsVerification &&
                  NiuPhotoModel.nstCiti2026.showsVerificationBadge &&
                  NiuPhotoField.allCases.allSatisfy { NiuPhotoModel.nstCiti2026.initial($0) == mtSport.initial($0) },
                  "NST Citi 2026 uses 4.3-inch Bluetooth photo defaults and remains unverified")
            let nlCiti = NiuPhotoModel.nlCiti2025
            check(nlCiti.title == "小牛 NL Citi 2025 4.3 寸" &&
                  nlCiti.showsVerificationBadge && nlCiti.repeatsByDefault == mtSport.repeatsByDefault &&
                  NiuPhotoField.allCases.allSatisfy { nlCiti.initial($0) == mtSport.initial($0) },
                  "NL Citi defaults match MT Sport")
            check(NiuPhotoModel.fsCiti2026.title == "小牛 FS Citi 2026 4.3 寸" &&
                  NiuPhotoModel.fsCiti2026.rawValue != NiuPhotoModel.nstCiti2026.rawValue &&
                  !NiuPhotoModel.fsCiti2026.repeatsByDefault &&
                  NiuPhotoModel.fsCiti2026.showsVerificationBadge &&
                  NiuPhotoField.allCases.allSatisfy { NiuPhotoModel.fsCiti2026.initial($0) == NiuPhotoModel.wind.initial($0) },
                  "FS Citi defaults match NX Wind")
            let nltCiti = NiuPhotoModel.nltCiti2025
            check(nltCiti.title == "小牛 NLT Citi 2025 4.3 寸" &&
                  nltCiti.rawValue != mtSport.rawValue &&
                  nltCiti.repeatsByDefault && !nltCiti.needsVerification && !nltCiti.showsVerificationBadge &&
                  NiuPhotoField.allCases.allSatisfy { nltCiti.initial($0) == mtSport.initial($0) } &&
                  nltCiti.initial(.width) == 345 && nltCiti.initial(.height) == 255 &&
                  nltCiti.initial(.first) == 50 && nltCiti.initial(.next) == 70 &&
                  nltCiti.initial(.interval) == 300 && nltCiti.initial(.payload) == 501 &&
                  nltCiti.initial(.limit) == 9216 &&
                  !NiuBLEPlayCompatSchedule.supports(model: nltCiti, protocolVersion: 20),
                  "NLT Citi 2025 shares MT Sport 2026 defaults with independent storage")
            let nltSuite = "local.photo.nltciti." + UUID().uuidString
            if let store = UserDefaults(suiteName: nltSuite) {
                defer { store.removePersistentDomain(forName: nltSuite) }
                store.set(60, forKey: "niu.photo.mtSport2026.next")
                store.set(1200, forKey: "niu.photo.mtSport2026.interval")
                store.set(90, forKey: "niu.photo.nltCiti2025.next")
                let sport = NiuPhotoModel.nstSport2025
                check(!sport.showsVerificationBadge && sport.repeatsByDefault &&
                      NiuPhotoField.allCases.allSatisfy { sport.initial($0) == nltCiti.initial($0) } &&
                      NiuPhotoField.next.read(for: sport, defaults: store) == 70,
                      "NST Sport uses NLT Citi defaults with independent storage")
                check(NiuPhotoField.next.read(for: .nltCiti2025, defaults: store) == 90 &&
                      NiuPhotoField.interval.read(for: .nltCiti2025, defaults: store) == 300,
                      "NLT Citi 2025 reads its own stored values without sharing MT Sport settings")
                store.removeObject(forKey: "niu.photo.nltCiti2025.next")
                check(NiuPhotoField.next.read(for: .nltCiti2025, defaults: store) == 70 &&
                      NiuPhotoField.next.read(for: .mtSport2026, defaults: store) == 60 &&
                      NiuPhotoField.interval.read(for: .mtSport2026, defaults: store) == 1200,
                      "NLT Citi 2025 falls back to MT Sport 2026 defaults, not stored MT Sport values")
            } else { check(false, "local NLT Citi store") }
            let nstSuite = "local.photo.nstciti." + UUID().uuidString
            if let nstStore = UserDefaults(suiteName: nstSuite) {
                defer { nstStore.removePersistentDomain(forName: nstSuite) }
                nstStore.set(60, forKey: "niu.photo.mtSport2026.next")
                nstStore.set(1200, forKey: "niu.photo.mtSport2026.interval")
                nstStore.set(66, forKey: "niu.photo.nltCiti2025.next")
                nstStore.set(90, forKey: "niu.photo.nstCiti2026.next")
                nstStore.set(1600, forKey: "niu.photo.nstCiti2026.interval")
                check(NiuPhotoField.next.read(for: .nstCiti2026, defaults: nstStore) == 90 &&
                      NiuPhotoField.interval.read(for: .nstCiti2026, defaults: nstStore) == 1600 &&
                      NiuPhotoField.next.read(for: .mtSport2026, defaults: nstStore) == 60 &&
                      NiuPhotoField.next.read(for: .nltCiti2025, defaults: nstStore) == 66,
                      "NST Citi 2026 reads its own stored values without sharing MT Sport or NLT Citi settings")
                nstStore.removeObject(forKey: "niu.photo.nstCiti2026.next")
                nstStore.removeObject(forKey: "niu.photo.nstCiti2026.interval")
                check(NiuPhotoField.next.read(for: .nstCiti2026, defaults: nstStore) == 70 &&
                      NiuPhotoField.interval.read(for: .nstCiti2026, defaults: nstStore) == 300 &&
                      NiuPhotoField.next.read(for: .mtSport2026, defaults: nstStore) == 60 &&
                      NiuPhotoField.next.read(for: .nltCiti2025, defaults: nstStore) == 66,
                      "NST Citi 2026 falls back to MT Sport 2026 defaults, not stored MT Sport or NLT Citi values")
            } else { check(false, "local NST Citi store") }
            let fsSuite = "local.photo.fsciti." + UUID().uuidString
            if let fsStore = UserDefaults(suiteName: fsSuite) {
                defer { fsStore.removePersistentDomain(forName: fsSuite) }
                fsStore.set(60, forKey: "niu.photo.mtSport2026.next")
                fsStore.set(1200, forKey: "niu.photo.mtSport2026.interval")
                fsStore.set(66, forKey: "niu.photo.nltCiti2025.next")
                fsStore.set(44, forKey: "niu.photo.wind.next")
                check(NiuPhotoField.next.read(for: .nlCiti2025, defaults: fsStore) == 70, "NL Citi ignores stored MT Sport overrides")
                fsStore.set(90, forKey: "niu.photo.fsCiti2026.next")
                fsStore.set(1600, forKey: "niu.photo.fsCiti2026.interval")
                check(NiuPhotoField.next.read(for: .fsCiti2026, defaults: fsStore) == 90 &&
                      NiuPhotoField.interval.read(for: .fsCiti2026, defaults: fsStore) == 1600 &&
                      NiuPhotoField.next.read(for: .mtSport2026, defaults: fsStore) == 60 &&
                      NiuPhotoField.next.read(for: .nltCiti2025, defaults: fsStore) == 66,
                      "FS Citi 2026 reads its own stored values without sharing MT Sport or NLT Citi settings")
                fsStore.removeObject(forKey: "niu.photo.fsCiti2026.next")
                fsStore.removeObject(forKey: "niu.photo.fsCiti2026.interval")
                check(NiuPhotoField.next.read(for: .fsCiti2026, defaults: fsStore) == 30 &&
                      NiuPhotoField.interval.read(for: .fsCiti2026, defaults: fsStore) == 300 &&
                      NiuPhotoField.next.read(for: .mtSport2026, defaults: fsStore) == 60 &&
                      NiuPhotoField.next.read(for: .nltCiti2025, defaults: fsStore) == 66,
                      "FS Citi restores NX Wind defaults independently")
            } else { check(false, "local FS Citi store") }
            let nxt2Citi = NiuPhotoModel.nxt2Citi2026
            check(nxt2Citi.title == "小牛 NXT2 Citi 2026 5 寸" &&
                  nxt2Citi.rawValue != nxtSport.rawValue &&
                  nxt2Citi.repeatsByDefault && nxt2Citi.needsVerification && nxt2Citi.showsVerificationBadge &&
                  nxt2Citi.initial(.width) == 345 && nxt2Citi.initial(.height) == 255 &&
                  nxt2Citi.initial(.first) == 50 && nxt2Citi.initial(.next) == 70 &&
                  nxt2Citi.initial(.interval) == 300 && nxt2Citi.initial(.payload) == 494 &&
                  nxt2Citi.initial(.group) == 30 && nxt2Citi.initial(.limit) == 9216 &&
                  !NiuBLEPlayCompatSchedule.supports(model: nxt2Citi, protocolVersion: 20),
                  "NXT2 Citi 2026 5-inch defaults and verification badge")
            let nxt2CitiSuite = "local.photo.nxt2citi." + UUID().uuidString
            if let store = UserDefaults(suiteName: nxt2CitiSuite) {
                defer { store.removePersistentDomain(forName: nxt2CitiSuite) }
                store.set(60, forKey: "niu.photo.nxtSport.next")
                store.set(1200, forKey: "niu.photo.nxtSport.interval")
                store.set(90, forKey: "niu.photo.nxt2Citi2026.next")
                store.set(1600, forKey: "niu.photo.nxt2Citi2026.interval")
                check(NiuPhotoField.next.read(for: .nxt2Citi2026, defaults: store) == 90 &&
                      NiuPhotoField.interval.read(for: .nxt2Citi2026, defaults: store) == 1600 &&
                      NiuPhotoField.interval.read(for: .nxtSport, defaults: store) == 1200,
                      "NXT2 Citi 2026 reads its own stored values without sharing NXT Sport settings")
                store.removeObject(forKey: "niu.photo.nxt2Citi2026.next")
                store.removeObject(forKey: "niu.photo.nxt2Citi2026.interval")
                check(NiuPhotoField.next.read(for: .nxt2Citi2026, defaults: store) == 70 &&
                      NiuPhotoField.interval.read(for: .nxt2Citi2026, defaults: store) == 300 &&
                      NiuPhotoField.next.read(for: .nxtSport, defaults: store) == 60 &&
                      NiuPhotoField.interval.read(for: .nxtSport, defaults: store) == 1200,
                      "NXT2 Citi 2026 falls back to its own defaults, not stored NXT Sport values")
            } else { check(false, "local NXT2 Citi store") }
            let nxt2Sport = NiuPhotoModel.nxt2Sport2026
            check(nxt2Sport.title == "小牛 NXT2 Sport 2026 5 寸" &&
                  nxt2Sport.rawValue != nxt2Citi.rawValue && nxt2Sport.rawValue != nxtSport.rawValue &&
                  nxt2Sport.repeatsByDefault && nxt2Sport.needsVerification && nxt2Sport.showsVerificationBadge &&
                  NiuPhotoField.allCases.allSatisfy { nxt2Sport.initial($0) == nxt2Citi.initial($0) } &&
                  !NiuBLEPlayCompatSchedule.supports(model: nxt2Sport, protocolVersion: 20),
                  "NXT2 Sport 2026 5-inch reuses Citi defaults with verification badge")
            let nxt2SportSuite = "local.photo.nxt2sport." + UUID().uuidString
            if let store = UserDefaults(suiteName: nxt2SportSuite) {
                defer { store.removePersistentDomain(forName: nxt2SportSuite) }
                store.set(90, forKey: "niu.photo.nxt2Citi2026.next")
                store.set(1500, forKey: "niu.photo.nxt2Citi2026.interval")
                store.set(80, forKey: "niu.photo.nxt2Sport2026.next")
                store.set(1800, forKey: "niu.photo.nxt2Sport2026.interval")
                check(NiuPhotoField.next.read(for: .nxt2Sport2026, defaults: store) == 80 &&
                      NiuPhotoField.interval.read(for: .nxt2Sport2026, defaults: store) == 1800 &&
                      NiuPhotoField.next.read(for: .nxt2Citi2026, defaults: store) == 90 &&
                      NiuPhotoField.interval.read(for: .nxt2Citi2026, defaults: store) == 1500,
                      "NXT2 Sport 2026 reads its own stored values without sharing Citi settings")
                store.removeObject(forKey: "niu.photo.nxt2Sport2026.next")
                store.removeObject(forKey: "niu.photo.nxt2Sport2026.interval")
                check(NiuPhotoField.next.read(for: .nxt2Sport2026, defaults: store) == 70 &&
                      NiuPhotoField.interval.read(for: .nxt2Sport2026, defaults: store) == 300 &&
                      NiuPhotoField.next.read(for: .nxt2Citi2026, defaults: store) == 90 &&
                      NiuPhotoField.interval.read(for: .nxt2Citi2026, defaults: store) == 1500,
                      "NXT2 Sport 2026 falls back to its own defaults, not stored Citi settings")
            } else { check(false, "local NXT2 Sport store") }
            let nxMarathon = NiuPhotoModel.nxMarathon2026
            check(nxMarathon.title == "小牛 NX 马拉松 2026 5 寸" &&
                  nxMarathon.rawValue != nxt2Sport.rawValue && nxMarathon.rawValue != nxt2Citi.rawValue &&
                  nxMarathon.repeatsByDefault && nxMarathon.needsVerification &&
                  nxMarathon.isExplicitlyUnverified && nxMarathon.showsVerificationBadge &&
                  nxMarathon.verificationBadgeLabel == "未验证" &&
                  nxMarathon.defaultBLEProtocolVersion() == 21 &&
                  NiuPhotoField.allCases.allSatisfy { nxMarathon.initial($0) == nxt2Sport.initial($0) } &&
                  nxMarathon.initial(.limit) == 9216 &&
                  NiuBLEV21SlowSchedule.supports(model: nxMarathon, protocolVersion: 21) &&
                  !NiuBLEPlayCompatSchedule.supports(model: nxMarathon, protocolVersion: 20),
                  "NX Marathon 2026 5-inch reuses NXT2 Sport defaults with explicit unverified label")
            check(NiuPhotoModel.allCases.filter { $0.isExplicitlyUnverified } == [.fxWind, .nxWindPlus, .fxWindPlus, .nlCiti2025, .nstCiti2026, .fsCiti2026, .nxtSport, .nxt2Citi2026, .nxt2Sport2026, .nxMarathon2026],
                  "unverified model labels match the README")
            let nxMarathonSuite = "local.photo.nxmarathon." + UUID().uuidString
            if let store = UserDefaults(suiteName: nxMarathonSuite) {
                defer { store.removePersistentDomain(forName: nxMarathonSuite) }
                store.set(80, forKey: "niu.photo.nxt2Sport2026.next")
                store.set(1800, forKey: "niu.photo.nxt2Sport2026.interval")
                store.set(90, forKey: "niu.photo.nxMarathon2026.next")
                store.set(1900, forKey: "niu.photo.nxMarathon2026.interval")
                check(NiuPhotoField.next.read(for: .nxMarathon2026, defaults: store) == 90 &&
                      NiuPhotoField.interval.read(for: .nxMarathon2026, defaults: store) == 1900 &&
                      NiuPhotoField.next.read(for: .nxt2Sport2026, defaults: store) == 80 &&
                      NiuPhotoField.interval.read(for: .nxt2Sport2026, defaults: store) == 1800,
                      "NX Marathon 2026 reads its own stored values without sharing NXT2 Sport settings")
                store.removeObject(forKey: "niu.photo.nxMarathon2026.next")
                store.removeObject(forKey: "niu.photo.nxMarathon2026.interval")
                check(NiuPhotoField.next.read(for: .nxMarathon2026, defaults: store) == 70 &&
                      NiuPhotoField.interval.read(for: .nxMarathon2026, defaults: store) == 300 &&
                      NiuPhotoField.next.read(for: .nxt2Sport2026, defaults: store) == 80 &&
                      NiuPhotoField.interval.read(for: .nxt2Sport2026, defaults: store) == 1800,
                      "NX Marathon 2026 falls back to its own defaults, not stored NXT2 Sport settings")
            } else { check(false, "local NX Marathon store") }
            check(NiuPhotoModel.wind.initial(.limit) == 9216 &&
                  NiuPhotoModel.wind.initial(.first) == 40 &&
                  NiuPhotoModel.wind.initial(.next) == 30 &&
                  NiuPhotoModel.wind.initial(.interval) == 300 &&
                  NiuPhotoModel.play.initial(.limit) == 3500 &&
                  NiuPhotoModel.play.initial(.first) == 50 &&
                  NiuPhotoModel.play.initial(.next) == 30 &&
                  NiuPhotoModel.play.initial(.interval) == 300 &&
                  NiuPhotoField.delay(chunks: 9, minimum: 450, adaptive: true) == 0.65 &&
                  NiuPhotoField.delay(chunks: 9, minimum: 300, adaptive: false) == 0.30, "independent photo limits and pacing")

            let hdSuite = "navigation.hd." + UUID().uuidString
            if let store = UserDefaults(suiteName: hdSuite) {
                defer { store.removePersistentDomain(forName: hdSuite) }
                for model in NiuPhotoModel.allCases {
                    check(NiuPhotoField.modelBool("hdNavigation", for: model, defaults: store, initial: true),
                          "HD defaults on per model")
                    NiuPhotoField.setModelBool("hdNavigation", value: false, for: model, defaults: store)
                    check(NiuPhotoField.hasStoredOverrides(for: model, defaults: store), "HD override")
                    NiuPhotoField.reset(for: model, defaults: store)
                    check(!NiuPhotoField.hasStoredOverrides(for: model, defaults: store), "HD reset")
                }
            } else { check(false, "local HD store") }

            // MARK: Adaptive transfer settings and pure feedback controller
            let originalTransfer = NiuPhotoField.adaptiveTransfer
            let originalReconnect = NiuPhotoField.autoReconnect
            NiuPhotoField.adaptiveTransfer = true
            check(NiuPhotoField.adaptiveTransfer, "adaptive transfer persists")
            NiuPhotoField.adaptiveTransfer = false
            check(!NiuPhotoField.adaptiveTransfer, "adaptive transfer defaults/persists off")
            NiuPhotoField.autoReconnect = true
            check(NiuPhotoField.autoReconnect, "auto reconnect persists")
            NiuPhotoField.autoReconnect = false
            check(!NiuPhotoField.autoReconnect, "auto reconnect defaults/persists off")
            NiuPhotoField.adaptiveTransfer = originalTransfer
            NiuPhotoField.autoReconnect = originalReconnect

            var adaptive = NiuBLEAdaptiveTransfer(
                upperQuality: 60,
                latencyHighMilliseconds: 900,
                latencyHealthyMilliseconds: 500,
                healthyFramesToRecover: 3,
                qualityDegradeStep: 8,
                qualityRecoverStep: 4,
                initialBackoffMilliseconds: 100,
                maxBackoffMilliseconds: 1500,
                backoffRecoverStepMilliseconds: 100)
            check(!adaptive.record(durationMilliseconds: 200, retransmits: 0),
                  "low latency is not stress")
            check(adaptive.quality == 60 && adaptive.backoffMilliseconds == 0,
                  "low latency keeps quality and backoff")
            check(adaptive.intervalMilliseconds(baseMilliseconds: 300) == 300 &&
                  adaptive.remainingDelayMilliseconds(baseMilliseconds: 300, elapsedMilliseconds: 200) == 100,
                  "manual shortest interval and elapsed deduction")
            check(adaptive.remainingDelayMilliseconds(baseMilliseconds: 0, elapsedMilliseconds: 0) == 0,
                  "zero shortest interval is allowed")
            check(adaptive.record(durationMilliseconds: 1200, retransmits: 0),
                  "high latency is stress")
            check(adaptive.quality == 52 && adaptive.backoffMilliseconds == 100,
                  "high latency lowers quality and backs off")
            check(adaptive.intervalMilliseconds(baseMilliseconds: 300) == 400 &&
                  adaptive.remainingDelayMilliseconds(baseMilliseconds: 300, elapsedMilliseconds: 250) == 150 &&
                  adaptive.remainingDelayMilliseconds(baseMilliseconds: 300, elapsedMilliseconds: 500) == 0,
                  "adaptive interval deducts elapsed time")
            check(adaptive.record(durationMilliseconds: 1200, retransmits: 0) &&
                  adaptive.quality == 44 && adaptive.backoffMilliseconds == 200,
                  "repeated stress degrades further")
            var retransmitAdaptive = NiuBLEAdaptiveTransfer(
                upperQuality: 60,
                latencyHighMilliseconds: 900,
                latencyHealthyMilliseconds: 500,
                healthyFramesToRecover: 3,
                qualityDegradeStep: 8,
                qualityRecoverStep: 4,
                initialBackoffMilliseconds: 100,
                maxBackoffMilliseconds: 1500,
                backoffRecoverStepMilliseconds: 100)
            check(retransmitAdaptive.record(durationMilliseconds: 100, retransmits: 1) &&
                  retransmitAdaptive.quality == 52 && retransmitAdaptive.backoffMilliseconds == 100 &&
                  retransmitAdaptive.intervalMilliseconds(baseMilliseconds: 0) == 100,
                  "retransmit feedback degrades even with fast confirmation")
            _ = adaptive.record(durationMilliseconds: 300, retransmits: 0)
            _ = adaptive.record(durationMilliseconds: 300, retransmits: 0)
            check(adaptive.quality == 44 && adaptive.backoffMilliseconds == 200,
                  "recovery waits for consecutive healthy frames")
            _ = adaptive.record(durationMilliseconds: 300, retransmits: 0)
            check(adaptive.quality == 48 && adaptive.backoffMilliseconds == 100,
                  "healthy streak recovers quality and backoff gradually")
            _ = adaptive.record(durationMilliseconds: 300, retransmits: 0)
            check(adaptive.quality == 52 && adaptive.backoffMilliseconds == 0,
                  "healthy recovery drains interval backoff")
            for _ in 0..<20 { _ = adaptive.record(durationMilliseconds: 300, retransmits: 0) }
            check(adaptive.quality == 60 && adaptive.backoffMilliseconds == 0,
                  "recovery never exceeds user quality or accumulates")
            check(adaptive.qualityForNextFrame(forceFull: true) == 60 &&
                  adaptive.intervalMilliseconds(baseMilliseconds: 300, forceFull: true) == 300,
                  "forced refresh uses configured quality and base interval")
            var medium = NiuBLEAdaptiveTransfer(
                upperQuality: 60,
                latencyHighMilliseconds: 900,
                latencyHealthyMilliseconds: 500,
                healthyFramesToRecover: 3,
                qualityDegradeStep: 8,
                qualityRecoverStep: 4,
                initialBackoffMilliseconds: 100,
                maxBackoffMilliseconds: 1500,
                backoffRecoverStepMilliseconds: 100)
            _ = medium.record(durationMilliseconds: 1500, retransmits: 0)
            _ = medium.record(durationMilliseconds: 300, retransmits: 0)
            _ = medium.record(durationMilliseconds: 300, retransmits: 0)
            _ = medium.record(durationMilliseconds: 700, retransmits: 0)
            check(medium.healthyStreak == 0 && medium.quality == 52 && medium.backoffMilliseconds == 100,
                  "medium latency breaks recovery streak without state change")
            var bounded = NiuBLEAdaptiveTransfer(
                upperQuality: 30,
                latencyHighMilliseconds: 900,
                latencyHealthyMilliseconds: 500,
                healthyFramesToRecover: 3,
                qualityDegradeStep: 8,
                qualityRecoverStep: 4,
                initialBackoffMilliseconds: 100,
                maxBackoffMilliseconds: 1500,
                backoffRecoverStepMilliseconds: 100)
            for _ in 0..<100 { _ = bounded.record(durationMilliseconds: 2000, retransmits: 2) }
            check(bounded.quality == 1 && bounded.backoffMilliseconds == 1500 &&
                  bounded.intervalMilliseconds(baseMilliseconds: 300) == 1800,
                  "quality and backoff bounds clamp repeated stress")
            for _ in 0..<500 { _ = bounded.record(durationMilliseconds: 100, retransmits: 0) }
            check(bounded.quality == 30 && bounded.backoffMilliseconds == 0,
                  "quality ceiling and backoff floor are restored after recovery")
            bounded.updateUpperQuality(12)
            check(bounded.upperQuality == 12 && bounded.quality <= 12,
                  "lowered manual quality clamps active quality")
            bounded.updateUpperQuality(5)
            check(bounded.quality == 5 && bounded.qualityForNextFrame(forceFull: true) == 5,
                  "manual quality stays the upper bound")
            bounded.reset(upperQuality: 25)
            check(bounded.quality == 25 && bounded.backoffMilliseconds == 0 && bounded.healthyStreak == 0,
                  "new session resets adaptive state")

            var byteAdaptive = NiuBLEAdaptiveTransfer(upperQuality: 60,
                                                      upperBytes: 3500)
            check(byteAdaptive.upperBytes == 3500 && byteAdaptive.targetBytes == 3500 &&
                  byteAdaptive.byteTargetForNextFrame() == 3500,
                  "dynamic byte target starts at user limit")
            check(byteAdaptive.record(durationMilliseconds: 1500, retransmits: 0, bytes: 3000) &&
                  byteAdaptive.targetBytes == 1600 &&
                  byteAdaptive.byteTargetForNextFrame(forceFull: true) == 3500,
                  "stress lowers byte target below slow target and forced keeps user limit")
            _ = byteAdaptive.record(durationMilliseconds: 1200, retransmits: 1, bytes: 1800)
            check(byteAdaptive.targetBytes == 1024, "byte target has a 1024 lower bound")
            for _ in 0..<10 {
                _ = byteAdaptive.record(durationMilliseconds: 1200, retransmits: 1, bytes: 900)
            }
            check(byteAdaptive.targetBytes == 1024, "repeated stress never goes below 1024")
            for _ in 0..<20 {
                _ = byteAdaptive.record(durationMilliseconds: 100, retransmits: 0, bytes: 1024)
            }
            check(byteAdaptive.targetBytes == 3500, "healthy streak recovers only to user limit")
            byteAdaptive.updateUpperBytes(99999)
            check(byteAdaptive.upperBytes == 9216, "byte target never exceeds 9216")
            byteAdaptive.updateUpperBytes(1024)
            check(byteAdaptive.upperBytes == 1024 && byteAdaptive.targetBytes == 1024,
                  "low user limit clamps active byte target")
            byteAdaptive.updateUpperBytes(6144)
            _ = byteAdaptive.record(durationMilliseconds: 1500, retransmits: 0, bytes: 5000)
            check(byteAdaptive.targetBytes < 6144 && byteAdaptive.fallbackToUpperBytes() &&
                  byteAdaptive.targetBytes == 6144 && !byteAdaptive.fallbackToUpperBytes(),
                  "fallback restores untouched user limit once")
            var resetBytes = NiuBLEAdaptiveTransfer(upperQuality: 60, upperBytes: 6144)
            _ = resetBytes.record(durationMilliseconds: 1500, retransmits: 0, bytes: 5000)
            resetBytes.reset(upperQuality: 25, upperBytes: 4096)
            check(resetBytes.quality == 25 && resetBytes.targetBytes == 4096 &&
                  resetBytes.byteTargetForNextFrame(forceFull: true) == 4096,
                  "new session resets adaptive byte target")

            var fastSlow = NiuBLEAdaptiveTransfer(upperQuality: 60, upperBytes: 9216)
            var verySlow = NiuBLEAdaptiveTransfer(upperQuality: 60, upperBytes: 9216)
            _ = fastSlow.record(durationMilliseconds: 950, retransmits: 0, bytes: 5000)
            _ = verySlow.record(durationMilliseconds: 3000, retransmits: 0, bytes: 5000)
            check(fastSlow.targetBytes == 3976 && verySlow.targetBytes == 1333 &&
                  verySlow.targetBytes < fastSlow.targetBytes,
                  "throughput budget distinguishes 950ms and 3000ms confirmations")
            var floorBytes = NiuBLEAdaptiveTransfer(upperQuality: 60, upperBytes: 5000)
            _ = floorBytes.record(durationMilliseconds: 5000, retransmits: 0, bytes: 5000)
            check(floorBytes.targetBytes == 1024, "throughput budget respects 1024 lower bound")
            var ceilingBytes = NiuBLEAdaptiveTransfer(upperQuality: 60, upperBytes: 3500)
            _ = ceilingBytes.record(durationMilliseconds: 950, retransmits: 0, bytes: 9000)
            check(ceilingBytes.targetBytes == 2476 && ceilingBytes.targetBytes <= ceilingBytes.upperBytes,
                  "throughput budget stays within user upper limit")
            for _ in 0..<20 {
                _ = fastSlow.record(durationMilliseconds: 200, retransmits: 0, bytes: 1000)
            }
            check(fastSlow.targetBytes == 9216, "stable healthy frames recover byte target gradually")
            var firstProtected = NiuBLEAdaptiveTransfer(upperQuality: 60, upperBytes: 6144)
            _ = firstProtected.record(durationMilliseconds: 2000, retransmits: 2, bytes: 3000)
            check(firstProtected.qualityForNextFrame() < 60 &&
                  firstProtected.byteTargetForNextFrame() < 6144,
                  "stressed link adapts subsequent frames")
            check(firstProtected.qualityForNextFrame(forceFull: true) == 60 &&
                  firstProtected.byteTargetForNextFrame(forceFull: true) == 6144 &&
                  firstProtected.intervalMilliseconds(baseMilliseconds: 300, forceFull: true) == 300,
                  "first or one-shot frame keeps full configured quality, limit and 300ms base interval")

            let retransmitTrace = [
                NiuBLEProjectionTransferEvent(stage: .groupConfirmed, at: 1, elapsed: 1,
                                              byteCount: 1000, chunkCount: 10, index: 9),
                NiuBLEProjectionTransferEvent(stage: .retransmitRequested, at: 1.1, elapsed: 1.1,
                                              byteCount: 1000, chunkCount: 10, index: 9, missingCount: 3),
                NiuBLEProjectionTransferEvent(stage: .retransmitRequested, at: 1.2, elapsed: 1.2,
                                              byteCount: 1000, chunkCount: 10, index: 9, missingCount: 2),
            ]
            check(NiuBLEProjectionRetransmitCounter.chunkCount(in: retransmitTrace) == 5,
                  "retransmit counter sums missing chunks in one ACK, not group events")

            var stats = NiuBLETransferStats(windowMilliseconds: 3000)
            check(stats.snapshot(nowMilliseconds: 0) == nil, "stats wait before first receipt")
            stats.record(completedAtMilliseconds: 1000, bytes: 3000, durationMilliseconds: 200,
                         retransmits: 1, chunks: 10, targetBytes: 4096)
            if let first = stats.snapshot(nowMilliseconds: 1000) {
                check(first.confirmedFrames == 1 &&
                      abs(first.fps - 1.0 / 3.0) < 0.0001 &&
                      abs(first.confirmMilliseconds - 200) < 0.0001 &&
                      abs(first.effectiveKiBPerSecond - 3000.0 / 1024.0 / 3.0) < 0.0001 &&
                      abs(first.retransmitPercent - 100.0 / 11.0) < 0.0001 &&
                      first.targetBytes == 4096,
                      "first confirmed frame stats")
            } else { check(false, "first stats snapshot missing") }
            stats.record(completedAtMilliseconds: 2000, bytes: 4096, durationMilliseconds: 100,
                         retransmits: 0, chunks: 12, targetBytes: 5120)
            if let second = stats.snapshot(nowMilliseconds: 2000) {
                check(second.confirmedFrames == 2 &&
                      abs(second.fps - 2.0 / 3.0) < 0.0001 &&
                      abs(second.confirmMilliseconds - 150) < 0.0001 &&
                      abs(second.effectiveKiBPerSecond - 7096.0 / 1024.0 / 3.0) < 0.0001 &&
                      second.targetBytes == 5120,
                      "sliding stats include gaps and real receipts")
            } else { check(false, "second stats snapshot missing") }
            check(stats.snapshot(nowMilliseconds: 4000)?.confirmedFrames == 2 &&
                  stats.snapshot(nowMilliseconds: 4001)?.confirmedFrames == 1 &&
                  stats.snapshot(nowMilliseconds: 5001) == nil,
                  "stale receipts expire to waiting instead of keeping inflated FPS")
            stats.reset()
            check(stats.snapshot(nowMilliseconds: 2000) == nil, "stats reset on stop or disconnect")

            // MARK: Bounded auto reconnect state machine
            var reconnect = NiuBLEAutoReconnect(maxAttempts: 3, backoffMilliseconds: [10, 20, 30])
            check(!reconnect.arm(identity: ""), "empty reconnect identity is refused")
            check(reconnect.arm(identity: "dev"), "reconnect arms bound identity")
            check(!reconnect.onUnexpectedDisconnect(enabled: false, nowMilliseconds: 0),
                  "reconnect requires explicit opt-in")
            check(reconnect.phase == .ready, "disabled disconnect leaves ready state")
            check(reconnect.onUnexpectedDisconnect(enabled: true, nowMilliseconds: 0),
                  "enabled disconnect schedules bounded retry")
            check(reconnect.phase == .waiting && reconnect.waitingRemainingMilliseconds(nowMilliseconds: 0) == 10,
                  "first reconnect waits backoff")
            check(reconnect.nextAttempt(nowMilliseconds: 9) == nil,
                  "reconnect attempt not due before backoff")
            let firstAttemptOptional = reconnect.nextAttempt(nowMilliseconds: 10)
            check(firstAttemptOptional?.attempt == 1 && firstAttemptOptional?.identity == "dev",
                  "first reconnect attempt uses bound identity")
            guard let firstAttempt = firstAttemptOptional else {
                fatalError("missing first reconnect attempt")
            }
            check(!reconnect.onAuthorizationAvailable(token: firstAttempt.token),
                  "reconnect does not resume before connected and authorized")
            check(reconnect.onConnected(token: firstAttempt.token) &&
                  reconnect.phase == .waitingAuthorization,
                  "connected reconnect waits for fresh authorization")
            check(!reconnect.onAuthorizationAvailable(token: firstAttempt.token + 99),
                  "stale authorization token is rejected")
            check(reconnect.onAuthorizationAvailable(token: firstAttempt.token) &&
                  reconnect.phase == .resumed,
                  "fresh authorization resumes reconnect")
            check(reconnect.onUnexpectedDisconnect(enabled: true, nowMilliseconds: 1000),
                  "next unexpected disconnect reuses bounded policy")
            var exhausted = NiuBLEAutoReconnect(maxAttempts: 3, backoffMilliseconds: [10, 20, 30])
            _ = exhausted.arm(identity: "dev")
            _ = exhausted.onUnexpectedDisconnect(enabled: true, nowMilliseconds: 0)
            guard let e1 = exhausted.nextAttempt(nowMilliseconds: 10) else {
                fatalError("missing reconnect attempt 1")
            }
            check(exhausted.onAttemptFailed(token: e1.token, nowMilliseconds: 10, reason: "connect") &&
                  exhausted.waitingRemainingMilliseconds(nowMilliseconds: 10) == 20,
                  "failed reconnect backs off further")
            guard let e2 = exhausted.nextAttempt(nowMilliseconds: 30) else {
                fatalError("missing reconnect attempt 2")
            }
            check(e2.attempt == 2 &&
                  exhausted.onAttemptFailed(token: e2.token, nowMilliseconds: 30, reason: "connect") &&
                  exhausted.waitingRemainingMilliseconds(nowMilliseconds: 30) == 30,
                  "second failed reconnect uses next bounded delay")
            guard let e3 = exhausted.nextAttempt(nowMilliseconds: 60) else {
                fatalError("missing reconnect attempt 3")
            }
            check(e3.attempt == 3 &&
                  !exhausted.onAttemptFailed(token: e3.token, nowMilliseconds: 60, reason: "connect") &&
                  exhausted.phase == .exhausted,
                  "reconnect exhausts after bounded attempts")
            check(exhausted.nextAttempt(nowMilliseconds: 10_000) == nil &&
                  !exhausted.onUnexpectedDisconnect(enabled: true, nowMilliseconds: 10_000) &&
                  !exhausted.onConnected(token: e3.token),
                  "exhausted reconnect needs manual retry")
            var cancelled = NiuBLEAutoReconnect(maxAttempts: 3, backoffMilliseconds: [10, 20, 30])
            _ = cancelled.arm(identity: "dev")
            _ = cancelled.onUnexpectedDisconnect(enabled: true, nowMilliseconds: 0)
            guard let c1 = cancelled.nextAttempt(nowMilliseconds: 10) else {
                fatalError("missing cancelled reconnect attempt")
            }
            cancelled.cancel(reason: "user")
            check(cancelled.phase == .cancelled &&
                  !cancelled.onConnected(token: c1.token) &&
                  !cancelled.onAuthorizationAvailable(token: c1.token) &&
                  !cancelled.onAttemptFailed(token: c1.token, nowMilliseconds: 20, reason: "late") &&
                  cancelled.nextAttempt(nowMilliseconds: 100) == nil,
                  "cancel rejects stale reconnect callbacks")
            check(cancelled.arm(identity: "dev") &&
                  cancelled.onUnexpectedDisconnect(enabled: true, nowMilliseconds: 100),
                  "manual restart can arm a fresh reconnect")
            guard let fresh = cancelled.nextAttempt(nowMilliseconds: 110) else {
                fatalError("missing fresh reconnect attempt")
            }
            check(fresh.token != c1.token, "fresh reconnect uses a new token")
            var rejected = NiuBLEAutoReconnect(maxAttempts: 3, backoffMilliseconds: [10, 20, 30])
            _ = rejected.arm(identity: "dev")
            _ = rejected.onUnexpectedDisconnect(enabled: true, nowMilliseconds: 0)
            guard let r1 = rejected.nextAttempt(nowMilliseconds: 10) else {
                fatalError("missing rejected reconnect attempt")
            }
            check(rejected.onConnected(token: r1.token) &&
                  rejected.rejectAuthorization(token: r1.token, reason: "denied") &&
                  rejected.phase == .manualRetry,
                  "authorization rejection stops reconnect")
            check(rejected.nextAttempt(nowMilliseconds: 1000) == nil &&
                  !rejected.onUnexpectedDisconnect(enabled: true, nowMilliseconds: 1000) &&
                  !rejected.onAttemptFailed(token: r1.token, nowMilliseconds: 1000, reason: "late") &&
                  !rejected.onAuthorizationAvailable(token: r1.token),
                  "rejected authorization never restarts automatically")
        } catch { check(false, "photo channel setup") }

        func expectError(_ name: String,
                         _ expected: NiuBLEProjectionError,
                         _ body: () throws -> Void) {
            do {
                try body()
                check(false, "\(name): expected \(expected)")
            } catch let error as NiuBLEProjectionError {
                check(error == expected, "\(name): got \(error), expected \(expected)")
            } catch {
                check(false, "\(name): unexpected non-module error \(error)")
            }
        }

        func expectAckError(_ name: String,
                            _ expected: NiuBLEProjectionInnerAckError,
                            _ body: () throws -> Void) {
            do {
                try body()
                check(false, "\(name): expected \(expected)")
            } catch let error as NiuBLEProjectionInnerAckError {
                check(error == expected, "\(name): got \(error), expected \(expected)")
            } catch {
                check(false, "\(name): unexpected non-ACK error \(error)")
            }
        }

        func expectNavigationError(_ name: String,
                                   _ expected: NiuNavigationAssemblyError,
                                   _ body: () throws -> Void) {
            do {
                try body()
                check(false, "\(name): expected \(expected)")
            } catch let error as NiuNavigationAssemblyError {
                check(error == expected, "\(name): got \(error), expected \(expected)")
            } catch {
                check(false, "\(name): unexpected non-navigation error \(error)")
            }
        }

        func hex(_ data: Data) -> String {
            return data.map { String(format: "%02X", $0) }.joined(separator: " ")
        }

        func drain(_ peer: MockPeer,
                   _ sender: NiuBLEProjectionSender,
                   now: TimeInterval) throws {
            while !peer.acknowledgements.isEmpty {
                let ack = peer.acknowledgements.removeFirst()
                try sender.receive(ack, now: now)
            }
        }

        // Shared known-answer data; the Python reference uses the same values.
        let knownMetadata = try! NiuBLEProjectionMetadata(width: 345,
                                                          height: 255,
                                                          byteLength: 12345)
        check(hex(knownMetadata.encoded) == "01 59 00 FF 00 00 30 39 00 01 00 00",
              "known metadata bytes")
        check(NiuBLEProjectionChecksum.sum16.value(for: Data("NiuBLE".utf8)) == 0x01FF,
              "known type-1 sum16")
        let testCRC = NiuBLEProjectionChecksum.reflectedCRC32(polynomial: 0xEDB88320)
        check(testCRC.value(for: Data("123456789".utf8)) == 0x2DFD2D88,
              "known type-2 CRC32 with test polynomial")

        // Canonical 13-byte navigation file info: 0x01 + unchanged metadata.
        let knownFileInfo = try! NiuBLEProjectionFileInfo(width: 345,
                                                          height: 255,
                                                          byteLength: 12345)
        check(hex(knownFileInfo.encoded) == "01 01 59 00 FF 00 00 30 39 00 01 00 00",
              "known 13-byte file info")
        check(knownFileInfo.encoded.count == NiuBLEProjectionFileInfo.encodedLength,
              "file info encoded length is 13")
        check(NiuBLEProjectionFileInfo(encoded: knownFileInfo.encoded) == knownFileInfo,
              "file info round trip")
        var wrongKind = knownFileInfo.encoded
        wrongKind[0] = 0x02
        check(NiuBLEProjectionFileInfo(encoded: wrongKind) == nil,
              "file info rejects wrong kind")
        check(NiuBLEProjectionFileInfo(encoded: Data(knownFileInfo.encoded.dropLast())) == nil,
              "file info rejects short length")
        var zeroWidth = knownFileInfo.encoded
        zeroWidth[1] = 0
        zeroWidth[2] = 0
        check(NiuBLEProjectionFileInfo(encoded: zeroWidth) == nil,
              "file info rejects zero width")
        var badFlags = knownFileInfo.encoded
        badFlags[9] = 0
        badFlags[10] = 2
        check(NiuBLEProjectionFileInfo(encoded: badFlags) == nil,
              "file info rejects non-canonical flags")

        // Verified INNER ACK data field: 4-byte echoed UInt32 + 14-byte group.
        check(NiuBLEProjectionInnerAck.groupLength == 14
                && NiuBLEProjectionInnerAck.encodedLength == 18,
              "INNER ACK 14/18-byte lengths")
        let successPacket = try! NiuBLEProjectionInnerAckCodec.encode(echoedIndex: 29,
                                                                      status: .success)
        check(hex(successPacket) == "00 00 00 1D 00 00 00 00 00 00 00 00 00 00 00 00 00 00",
              "known INNER ACK success bytes")
        let successAck = try! NiuBLEProjectionInnerAckCodec.decode(successPacket,
                                                                   expectedEchoedIndex: 29,
                                                                   group: 0...29)
        check(successAck.echoedIndex == 29
                && successAck.status == .success
                && successAck.missingIndices.isEmpty,
              "INNER ACK success decodes")
        let successGroup = successPacket.subdata(in: 4..<18)
        let successGroupDecoded = try! NiuBLEProjectionInnerAckCodec.decodeGroup(successGroup,
                                                                                 group: 0...29)
        check(successGroupDecoded.status == .success
                && successGroupDecoded.missingIndices.isEmpty,
              "INNER ACK 14-byte group decodes")

        let missingPacket = try! NiuBLEProjectionInnerAckCodec.encode(echoedIndex: 29,
                                                                      status: .missing,
                                                                      missingIndices: [0, 5, 29])
        let missingAck = try! NiuBLEProjectionInnerAckCodec.decode(missingPacket,
                                                                   expectedEchoedIndex: 29,
                                                                   group: 0...29)
        check(missingAck.status == .missing
                && missingAck.missingIndices == [0, 5, 29],
              "INNER ACK missing list decodes")
        let semanticAck = missingAck.semanticAcknowledgement(sessionToken: 0xABCD,
                                                             confirmedThroughIndex: 29)
        check(semanticAck.sessionToken == 0xABCD
                && semanticAck.confirmedThroughIndex == 29
                && semanticAck.missingIndices == [0, 5, 29],
              "INNER ACK bridges to semantic acknowledgement")

        expectAckError("INNER ACK short length", .invalidLength(17)) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(Data(successPacket.prefix(17)),
                                                         expectedEchoedIndex: 29,
                                                         group: 0...29)
        }
        expectAckError("INNER ACK stale echo",
                       .staleEchoedIndex(expected: 30, received: 29)) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(successPacket,
                                                         expectedEchoedIndex: 30,
                                                         group: 0...29)
        }
        expectAckError("INNER ACK missing count 0", .invalidMissingCount(0)) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 1, count: 0, missing: []),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK missing count 7", .invalidMissingCount(7)) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 1, count: 7, missing: []),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK duplicate missing", .duplicateMissingIndex(4)) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 1, count: 2, missing: [4, 4]),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK missing out of window", .missingIndexOutOfWindow(30)) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 1, count: 1, missing: [30]),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK success with missing", .invalidMissingCount(1)) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 0, count: 1, missing: []),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK checksum status", .checksumFailure) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 2, count: 0, missing: []),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK unstable status", .unstable) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 3, count: 0, missing: []),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK wrong sequence status", .wrongSequence) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 4, count: 0, missing: []),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK unknown status", .unknownStatus(0x7F)) {
            _ = try NiuBLEProjectionInnerAckCodec.decode(
                rawInnerAck(echoedIndex: 29, status: 0x7F, count: 0, missing: []),
                expectedEchoedIndex: 29,
                group: 0...29
            )
        }
        expectAckError("INNER ACK encode duplicate", .duplicateMissingIndex(4)) {
            _ = try NiuBLEProjectionInnerAckCodec.encode(echoedIndex: 1,
                                                         status: .missing,
                                                         missingIndices: [4, 4])
        }
        expectAckError("INNER ACK encode checksum", .checksumFailure) {
            _ = try NiuBLEProjectionInnerAckCodec.encode(echoedIndex: 1,
                                                         status: .checksum)
        }

        check(NiuBLEProjectionFraming.payloadBudget(mtu: 23, protocolVersion: 20) == 12,
              "payload budget MTU 23 / v20 always reserves three ATT bytes")
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 23, protocolVersion: 21) == 8,
              "payload budget MTU 23 / v21")
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 100, protocolVersion: 20) == 89,
              "payload budget MTU 100 / v20")
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 100, protocolVersion: 21) == 82,
              "payload budget MTU 100 / v21")
        check(NiuBLEProjectionFraming.chunkCount(byteLength: 100, payloadBudget: 15) == 7,
              "chunk count 100 / 15")
        check(NiuBLEProjectionPacing.interval(speedKmh: nil) == 3,
              "pacing fallback")
        check(NiuBLEProjectionPacing.interval(speedKmh: 29.9) == 2,
              "pacing below 30 km/h")
        check(NiuBLEProjectionPacing.interval(speedKmh: 30) == 3,
              "pacing at 30 km/h")
        check(NiuBLEProjectionPacing.interval(speedKmh: Double.nan) == 3,
              "pacing non-finite speed fallback")

        let vector = Data((0..<100).map { UInt8($0) })
        check(vector.subdata(in: 90..<100).count == 10,
              "known last chunk length 10")

        let configuration = NiuBLEProjectionConfiguration()
        let payload = syntheticPayload(count: 5000)
        let peer = MockPeer(mtu: 100, protocolVersion: 21)
        let sender = try! NiuBLEProjectionSender(transport: peer, configuration: configuration)

        try! sender.begin(fileData: payload,
                          width: 345,
                          height: 255,
                          speedKmh: nil,
                          now: 0)
        try! drain(peer, sender, now: 0)

        check(peer.protocolViolation == nil, "peer saw no protocol violation")
        check(sender.state == .completed, "loopback transfer completed")
        check(peer.reassembledData() == payload, "loopback reassembled exact bytes")
        check(peer.descriptor?.payloadBudget == 82, "descriptor uses budget 82")
        check(peer.descriptor?.chunkCount == 61, "descriptor uses 61 chunks")
        check(peer.confirmRequests == [29, 59, 60], "confirm each group of 30 and last")
        check(peer.descriptor?.checksumValue == UInt32(sum16(payload)),
              "descriptor checksum matches payload")
        check(sender.jpegQuality == 0.70, "quality steps to 0.70 after first ACK")

        // A peer that ACKs synchronously from inside send() must not lose the
        // ACK because the sender entered its waiting state too late.
        let synchronousPeer = MockPeer(mtu: 100, protocolVersion: 21)
        synchronousPeer.deliverAcknowledgementsSynchronously = true
        let synchronousSender = try! NiuBLEProjectionSender(transport: synchronousPeer,
                                                            configuration: configuration)
        synchronousPeer.acknowledgementHandler = { [weak synchronousSender] ack in
            guard let sender = synchronousSender else { return }
            _ = try? sender.receive(ack, now: 0)
        }
        try! synchronousSender.begin(fileData: payload,
                                     width: 345,
                                     height: 255,
                                     speedKmh: nil,
                                     now: 0)
        check(synchronousSender.state == .completed,
              "synchronous ACK completes before begin returns")
        check(synchronousPeer.acknowledgements.isEmpty,
              "synchronous ACK was not queued twice")
        check(synchronousPeer.reassembledData() == payload,
              "synchronous ACK reassembled exact bytes")
        check(synchronousPeer.confirmRequests == [29, 59, 60],
              "synchronous ACK kept group confirms")

        // A Data slice with a non-zero startIndex must be normalized to zero.
        let prefix = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE])
        let outer = prefix + payload
        let sliced = outer[prefix.count...]
        let slicePeer = MockPeer(mtu: 100, protocolVersion: 21)
        let sliceSender = try! NiuBLEProjectionSender(transport: slicePeer,
                                                      configuration: configuration)
        try! sliceSender.begin(fileData: sliced,
                               width: 345,
                               height: 255,
                               speedKmh: nil,
                               now: 0)
        try! drain(slicePeer, sliceSender, now: 0)
        check(sliceSender.state == .completed, "Data slice transfer completes")
        check(slicePeer.reassembledData() == Data(sliced),
              "Data slice reassembled exact bytes")
        check(slicePeer.descriptor?.metadata.byteLength == UInt32(payload.count),
              "Data slice metadata length is zero-based")

        expectError("pacing below 3 s fallback",
                    .pacingWait(remaining: 0.5)) {
            try sender.begin(fileData: payload,
                             width: 345,
                             height: 255,
                             speedKmh: nil,
                             now: 2.5)
        }
        check(sender.state == .completed, "pacing rejection leaves completed state")

        sender.restart()
        check(sender.jpegQuality == 0.50, "restart resets quality to 0.50")

        // Missing first ACK: retry the same group, then finish.
        let retryPeer = MockPeer(mtu: 100, protocolVersion: 21)
        retryPeer.ignoreConfirms = 1
        let retrySender = try! NiuBLEProjectionSender(transport: retryPeer,
                                                      configuration: configuration)
        try! retrySender.begin(fileData: payload,
                               width: 345,
                               height: 255,
                               speedKmh: nil,
                               now: 0)
        check(retryPeer.confirmRequests.count == 1, "retry peer ignored first confirm")
        retrySender.tick(now: 5.1)
        check(retryPeer.confirmRequests.count == 2, "timeout retried the group")
        if case .awaitingAcknowledgement(_, let retryAttempt) = retrySender.state {
            check(retryAttempt == 1, "retry attempt count is 1")
        } else {
            check(false, "retry sender still awaiting acknowledgement")
        }
        try! drain(retryPeer, retrySender, now: 5.1)
        check(retrySender.state == .completed, "retry eventually completes")
        check(retryPeer.reassembledData() == payload, "retry reassembled exact bytes")

        // Never ACK: bounded retries must fail closed.
        let timeoutPeer = MockPeer(mtu: 100, protocolVersion: 21)
        timeoutPeer.ignoreConfirms = 10
        let timeoutSender = try! NiuBLEProjectionSender(transport: timeoutPeer,
                                                        configuration: configuration)
        try! timeoutSender.begin(fileData: payload,
                                 width: 345,
                                 height: 255,
                                 speedKmh: nil,
                                 now: 0)
        for instant in [5.1, 10.2, 15.3, 20.4] {
            timeoutSender.tick(now: instant)
        }
        if case .failed(.acknowledgementTimeout(let attempts)) = timeoutSender.state {
            check(attempts == 4, "timeout fails after bounded attempts")
        } else {
            check(false, "timeout sender failed closed, got \(timeoutSender.state)")
        }
        check(timeoutPeer.confirmRequests.count == 4, "timeout sent initial plus 3 retries")

        // Wrong index and wrong session are rejected.
        let wrongPeer = MockPeer(mtu: 100, protocolVersion: 21)
        wrongPeer.ackIndexOverride = 0
        let wrongSender = try! NiuBLEProjectionSender(transport: wrongPeer,
                                                      configuration: configuration)
        try! wrongSender.begin(fileData: payload,
                               width: 345,
                               height: 255,
                               speedKmh: nil,
                               now: 0)
        let wrongAck = wrongPeer.acknowledgements.removeFirst()
        expectError("stale ack index",
                    .staleAcknowledgement(expected: 29, received: 0)) {
            try wrongSender.receive(wrongAck, now: 0)
        }
        check(wrongSender.state == .failed(.staleAcknowledgement(expected: 29, received: 0)),
              "stale ack fails closed")

        let sessionPeer = MockPeer(mtu: 100, protocolVersion: 21)
        sessionPeer.ackSessionOverride = 0xDEAD_BEEF
        let sessionSender = try! NiuBLEProjectionSender(transport: sessionPeer,
                                                        configuration: configuration)
        try! sessionSender.begin(fileData: payload,
                                 width: 345,
                                 height: 255,
                                 speedKmh: nil,
                                 now: 0)
        let sessionAck = sessionPeer.acknowledgements.removeFirst()
        expectError("stale session",
                    .sessionMismatch(expected: sessionPeer.sessionToken,
                                     received: 0xDEAD_BEEF)) {
            try sessionSender.receive(sessionAck, now: 0)
        }

        // A live token change fails the current file closed. restart() binds
        // the transport's new per-file token for a fresh transfer.
        let rotationPeer = MockPeer(sessionToken: 0x1111_2222,
                                    mtu: 100,
                                    protocolVersion: 21)
        let rotationSender = try! NiuBLEProjectionSender(transport: rotationPeer,
                                                         configuration: configuration)
        try! rotationSender.begin(fileData: payload,
                                  width: 345,
                                  height: 255,
                                  speedKmh: nil,
                                  now: 0)
        rotationPeer.sessionToken = 0x3333_4444
        rotationSender.tick(now: 1)
        check(rotationSender.state == .failed(.sessionMismatch(expected: 0x1111_2222,
                                                               received: 0x3333_4444)),
              "live session change fails closed")
        rotationSender.restart()
        try! rotationSender.begin(fileData: payload,
                                  width: 345,
                                  height: 255,
                                  speedKmh: nil,
                                  now: 2)
        try! drain(rotationPeer, rotationSender, now: 2)
        check(rotationSender.state == .completed,
              "restart binds the new session token")
        check(rotationPeer.reassembledData() == payload,
              "post-restart transfer reassembled exact bytes")

        // Disconnect and transport failure fail closed.
        let disconnectPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let disconnectSender = try! NiuBLEProjectionSender(transport: disconnectPeer,
                                                           configuration: configuration)
        try! disconnectSender.begin(fileData: payload,
                                    width: 345,
                                    height: 255,
                                    speedKmh: nil,
                                    now: 0)
        disconnectPeer.isConnected = false
        disconnectSender.tick(now: 1)
        check(disconnectSender.state == .failed(.disconnected),
              "disconnect fails closed")

        let brokenPeer = MockPeer(mtu: 100, protocolVersion: 21)
        brokenPeer.failSends = true
        let brokenSender = try! NiuBLEProjectionSender(transport: brokenPeer,
                                                       configuration: configuration)
        expectError("transport send failure", .transportFailure) {
            try brokenSender.begin(fileData: payload,
                                   width: 345,
                                   height: 255,
                                   speedKmh: nil,
                                   now: 0)
        }

        // Boundary checks.
        let smallPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let smallSender = try! NiuBLEProjectionSender(transport: smallPeer,
                                                      configuration: configuration)
        expectError("file below 2048 bytes", .fileTooSmall(2047)) {
            try smallSender.begin(fileData: Data(count: 2047),
                                  width: 345,
                                  height: 255,
                                  speedKmh: nil,
                                  now: 0)
        }

        let smallLimitConfiguration = NiuBLEProjectionConfiguration(maximumFileBytes: 4096)
        let largePeer = MockPeer(mtu: 100, protocolVersion: 21)
        let largeSender = try! NiuBLEProjectionSender(transport: largePeer,
                                                      configuration: smallLimitConfiguration)
        expectError("file above configured maximum", .fileTooLarge(5000)) {
            try largeSender.begin(fileData: payload,
                                  width: 345,
                                  height: 255,
                                  speedKmh: nil,
                                  now: 0)
        }

        let badMetadataPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let badMetadataSender = try! NiuBLEProjectionSender(transport: badMetadataPeer,
                                                            configuration: configuration)
        expectError("zero width metadata", .invalidMetadata) {
            try badMetadataSender.begin(fileData: Data(count: 2048),
                                        width: 0,
                                        height: 255,
                                        speedKmh: nil,
                                        now: 0)
        }

        let badTransportPeer = MockPeer(mtu: 1, protocolVersion: 20)
        let badTransportSender = try! NiuBLEProjectionSender(transport: badTransportPeer,
                                                             configuration: configuration)
        expectError("MTU leaves no payload budget", .invalidTransport) {
            try badTransportSender.begin(fileData: Data(count: 2048),
                                         width: 345,
                                         height: 255,
                                         speedKmh: nil,
                                         now: 0)
        }

        let hugeConfiguration = NiuBLEProjectionConfiguration(maximumFileBytes: 100000,
                                                              maxPayloadBudget: 1)
        let hugePeer = MockPeer(mtu: 23, protocolVersion: 20)
        let hugeSender = try! NiuBLEProjectionSender(transport: hugePeer,
                                                     configuration: hugeConfiguration)
        expectError("chunk count exceeds UInt16", .tooManyChunks(65536)) {
            try hugeSender.begin(fileData: Data(count: 65536),
                                 width: 345,
                                 height: 255,
                                 speedKmh: nil,
                                 now: 0)
        }

        let busyPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let busySender = try! NiuBLEProjectionSender(transport: busyPeer,
                                                     configuration: configuration)
        try! busySender.begin(fileData: payload,
                              width: 345,
                              height: 255,
                              speedKmh: nil,
                              now: 0)
        expectError("one file at a time", .busy) {
            try busySender.begin(fileData: payload,
                                 width: 345,
                                 height: 255,
                                 speedKmh: nil,
                                 now: 1)
        }

        let clockPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let clockSender = try! NiuBLEProjectionSender(transport: clockPeer,
                                                      configuration: configuration)
        try! clockSender.begin(fileData: payload,
                               width: 345,
                               height: 255,
                               speedKmh: nil,
                               now: 10)
        clockSender.tick(now: 9)
        check(clockSender.state == .failed(.nonMonotonicTime),
              "clock regression fails closed")

        // A stale ACK is rejected before it can advance the monotonic clock.
        let staleClockPeer = MockPeer(mtu: 100, protocolVersion: 21)
        staleClockPeer.ackIndexOverride = 0
        let staleClockSender = try! NiuBLEProjectionSender(transport: staleClockPeer,
                                                           configuration: configuration)
        try! staleClockSender.begin(fileData: payload,
                                    width: 345,
                                    height: 255,
                                    speedKmh: nil,
                                    now: 0)
        let staleClockAck = staleClockPeer.acknowledgements.removeFirst()
        expectError("stale ack before clock update",
                    .staleAcknowledgement(expected: 29, received: 0)) {
            try staleClockSender.receive(staleClockAck, now: -5)
        }
        check(staleClockSender.state == .failed(.staleAcknowledgement(expected: 29,
                                                                      received: 0)),
              "stale ack beats clock regression")

        let nonFinitePeer = MockPeer(mtu: 100, protocolVersion: 21)
        let nonFiniteSender = try! NiuBLEProjectionSender(transport: nonFinitePeer,
                                                          configuration: configuration)
        expectError("non-finite begin time", .invalidTime) {
            try nonFiniteSender.begin(fileData: payload,
                                      width: 345,
                                      height: 255,
                                      speedKmh: nil,
                                      now: .nan)
        }
        check(nonFiniteSender.state == .failed(.invalidTime),
              "non-finite begin time fails closed")

        let nonFiniteTickPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let nonFiniteTickSender = try! NiuBLEProjectionSender(transport: nonFiniteTickPeer,
                                                              configuration: configuration)
        try! nonFiniteTickSender.begin(fileData: payload,
                                       width: 345,
                                       height: 255,
                                       speedKmh: nil,
                                       now: 0)
        nonFiniteTickSender.tick(now: .infinity)
        check(nonFiniteTickSender.state == .failed(.invalidTime),
              "non-finite tick time fails closed")

        let infiniteTimeoutConfiguration = NiuBLEProjectionConfiguration(
            acknowledgementTimeout: .infinity
        )
        do {
            _ = try NiuBLEProjectionSender(transport: nonFinitePeer,
                                           configuration: infiniteTimeoutConfiguration)
            check(false, "non-finite timeout rejected")
        } catch let error as NiuBLEProjectionError {
            check(error == .invalidConfiguration,
                  "non-finite timeout rejected")
        } catch {
            check(false, "non-finite timeout returned unexpected error")
        }

        check(NiuBLEControllerStateMapping.state(for: .systemConnected,
                                                 authorizedSessionReady: true) == .systemConnected,
              "system connected never implies ready")
        check(NiuBLEControllerStateMapping.state(for: .serviceDetected,
                                                 authorizedSessionReady: false) == .serviceDetectedWaitingForAuthorizedSession,
              "service detected waits for authorized session")
        check(NiuBLEControllerStateMapping.state(for: .serviceDetected,
                                                 authorizedSessionReady: true) == .ready,
              "explicit ready session maps ready")
        check(NiuBLEControllerStateMapping.state(for: .disconnected,
                                                 authorizedSessionReady: true) == .disconnected,
              "disconnect wins over stale readiness")

        let loopbackPayload = syntheticPayload(count: 5000)
        let normalLoopback = NiuBLEProjectionLoopback.run(
            fileData: loopbackPayload, width: 345, height: 255,
            mtu: 100, protocolVersion: 21, minimumFileBytes: 1,
            payloadLimit: nil, chunkGroupSize: 30, busyTimeout: 0.2,
            simulateDropAt: nil
        )
        check(normalLoopback.completed && normalLoopback.integrityVerified,
              "loopback normal transfer and integrity")
        check(normalLoopback.chunkCount == 61 && normalLoopback.ackGroupCount == 3,
              "loopback normal 61 chunks / 3 ACK groups including tail")
        check(normalLoopback.retransmissionCount == 0 && normalLoopback.simulatedDropIndex == nil,
              "loopback normal no retransmit")
        check(normalLoopback.fileInfoVerified,
              "loopback consumes canonical 13-byte file info")
        check(normalLoopback.decodedAcknowledgementCount == 3,
              "loopback decodes each INNER ACK byte field")

        let droppedLoopback = NiuBLEProjectionLoopback.run(
            fileData: loopbackPayload, width: 345, height: 255,
            mtu: 100, protocolVersion: 21, minimumFileBytes: 1,
            payloadLimit: nil, chunkGroupSize: 30, busyTimeout: 0.2,
            simulateDropAt: 0
        )
        check(droppedLoopback.completed && droppedLoopback.integrityVerified,
              "loopback one dropped chunk reassembles exactly")
        check(droppedLoopback.simulatedDropIndex == 0 && droppedLoopback.retransmissionCount == 1,
              "loopback deliberate loss retransmitted once")
        check(droppedLoopback.ackGroupCount == 3,
              "loopback selective retransmit does not add an ACK group")

        let twoLost = NiuBLEProjectionLoopback.run(
            fileData: loopbackPayload, width: 345, height: 255,
            mtu: 100, protocolVersion: 21, minimumFileBytes: 1,
            payloadLimit: nil, chunkGroupSize: 30, busyTimeout: 0.2,
            simulateDropAt: 0, dropSecondChunk: true
        )
        check(twoLost.completed && twoLost.integrityVerified && twoLost.retransmissionCount == 2,
              "static image recovers two missing chunks")
        let regressionLoopback = NiuBLEProjectionLoopback.run(
            fileData: syntheticPayload(count: 12345), width: 345, height: 255,
            mtu: 100, protocolVersion: 21, minimumFileBytes: 1,
            payloadLimit: nil, chunkGroupSize: 30, busyTimeout: 0.2,
            simulateDropAt: 0
        )
        check(regressionLoopback.completed && regressionLoopback.integrityVerified,
              "loopback 12345-byte regression completed with exact bytes")
        check(regressionLoopback.chunkCount == 151 && regressionLoopback.ackGroupCount == 6,
              "loopback 12345-byte regression counts 6 completed ACK groups")
        check(regressionLoopback.retransmissionCount == 1 && regressionLoopback.simulatedDropIndex == 0,
              "loopback 12345-byte regression retransmits dropped index 0 once")

        let oneByteGroupLoopback = NiuBLEProjectionLoopback.run(
            fileData: syntheticPayload(count: 12345), width: 345, height: 255,
            mtu: 100, protocolVersion: 21, minimumFileBytes: 1,
            payloadLimit: 1, chunkGroupSize: 1, busyTimeout: 0.2,
            simulateDropAt: 0
        )
        check(oneByteGroupLoopback.completed && oneByteGroupLoopback.integrityVerified,
              "loopback payload 1 / group 1 completes 12345 chunks")
        check(oneByteGroupLoopback.chunkCount == 12345
                && oneByteGroupLoopback.ackGroupCount == 12345
                && oneByteGroupLoopback.payloadBudget == 1,
              "loopback payload 1 / group 1 counts 12345 completed ACK groups")
        check(oneByteGroupLoopback.retransmissionCount == 1
                && oneByteGroupLoopback.simulatedDropIndex == 0,
              "loopback payload 1 / group 1 retransmits index 0 once")

        let skippedLoopback = NiuBLEProjectionLoopback.run(
            fileData: loopbackPayload, width: 345, height: 255,
            mtu: 100, protocolVersion: 21, minimumFileBytes: 6000,
            payloadLimit: nil, chunkGroupSize: 30, busyTimeout: 0.2,
            simulateDropAt: nil
        )
        check(!skippedLoopback.completed && !skippedLoopback.integrityVerified,
              "loopback minimum skip reports no success")
        check(skippedLoopback.error == .fileTooSmall(5000),
              "loopback minimum skip error")

        let manualCapLoopback = NiuBLEProjectionLoopback.run(
            fileData: syntheticPayload(count: 500), width: 345, height: 255,
            mtu: 100, protocolVersion: 21, minimumFileBytes: 1,
            payloadLimit: 20, chunkGroupSize: 30, busyTimeout: 0.2,
            simulateDropAt: nil
        )
        check(manualCapLoopback.completed && manualCapLoopback.integrityVerified
                && manualCapLoopback.payloadBudget == 20,
              "loopback manual payload cap")
        let zeroMinimumLoopback = NiuBLEProjectionLoopback.run(
            fileData: syntheticPayload(count: 10), width: 64, height: 64,
            mtu: 100, protocolVersion: 21, minimumFileBytes: 0,
            payloadLimit: nil, chunkGroupSize: 30, busyTimeout: 0.2,
            simulateDropAt: nil
        )
        check(zeroMinimumLoopback.completed && zeroMinimumLoopback.integrityVerified,
              "loopback minimum 0 allows non-empty file")

        let invalidMissingPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let invalidMissingSender = try! NiuBLEProjectionSender(transport: invalidMissingPeer,
                                                               configuration: configuration)
        try! invalidMissingSender.begin(fileData: payload,
                                        width: 345, height: 255,
                                        speedKmh: nil, now: 0)
        do {
            try invalidMissingSender.receive(
                NiuBLEProjectionAcknowledgement(sessionToken: invalidMissingPeer.sessionToken,
                                                confirmedThroughIndex: 29,
                                                missingIndices: [30]),
                now: 0
            )
            check(false, "invalid missing index rejected")
        } catch let error as NiuBLEProjectionError {
            check(error == .invalidMissingIndices, "invalid missing index rejected")
        } catch {
            check(false, "invalid missing index unexpected error")
        }
        check(invalidMissingSender.state == .failed(.invalidMissingIndices),
              "invalid missing index fails closed")
        for missing in [[UInt16(0), 1, 2, 3, 4, 5, 6], [1, 1]] {
            let peer = MockPeer(mtu: 100, protocolVersion: 21)
            let sender = try! NiuBLEProjectionSender(transport: peer,
                                                     configuration: configuration)
            try! sender.begin(fileData: payload, width: 345, height: 255,
                              speedKmh: nil, now: 0)
            do {
                try sender.receive(
                    NiuBLEProjectionAcknowledgement(sessionToken: peer.sessionToken,
                                                    confirmedThroughIndex: 29,
                                                    missingIndices: missing),
                    now: 0)
                check(false, "missing list count/duplicate rejected")
            } catch let error as NiuBLEProjectionError {
                check(error == .invalidMissingIndices, "missing list count/duplicate rejected")
            } catch {
                check(false, "missing list count/duplicate unexpected error")
            }
            check(sender.state == .failed(.invalidMissingIndices),
                  "invalid missing list fails closed")
        }
        let groupStartPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let groupStartSender = try! NiuBLEProjectionSender(
            transport: groupStartPeer,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 2,
                                                         acknowledgementTimeout: 1))
        try! groupStartSender.begin(fileData: payload, width: 345, height: 255,
                                    speedKmh: nil, now: 0)
        try! groupStartSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: groupStartPeer.sessionToken,
                                            confirmedThroughIndex: 1),
            now: 0.01)
        do {
            try groupStartSender.receive(
                NiuBLEProjectionAcknowledgement(sessionToken: groupStartPeer.sessionToken,
                                                confirmedThroughIndex: 3,
                                                missingIndices: [1]),
                now: 0.02)
            check(false, "missing index outside the current group rejected")
        } catch let error as NiuBLEProjectionError {
            check(error == .invalidMissingIndices,
                  "missing index outside the current group rejected")
        } catch {
            check(false, "out-of-group missing index unexpected error")
        }
        check(groupStartSender.state == .failed(.invalidMissingIndices),
              "out-of-group missing index fails closed")

        // Internal navigation transport: no UI wiring, but fake-channel tests cover
        // single-flight writes, stale generations, write limits, notification binding
        // and timeout fail-closed behavior.
        let serialChannel = MockNavigationChannel()
        serialChannel.autoComplete = false
        let serialTransport = NiuBLEProjectionNavigationTransport(channel: serialChannel,
                                                                  timeout: 2)
        try! serialTransport.send(.confirmRequest(throughIndex: 1))
        check(serialChannel.frames.count == 1,
              "navigation transport starts one write")
        try! serialTransport.send(.confirmRequest(throughIndex: 2))
        check(serialChannel.frames.count == 1 && serialTransport.pendingWriteCount == 1,
              "navigation transport serializes queued writes")
        serialChannel.finishNext(.success(()))
        check(serialChannel.frames.count == 2,
              "navigation transport starts next after completion")
        serialChannel.finishNext(.success(()))
        check(serialTransport.state == .idle,
              "navigation transport returns idle")
        check(serialTransport.observedMaximumWriteLength == 32,
              "navigation transport records observed write limit")

        let writeErrorChannel = MockNavigationChannel()
        writeErrorChannel.autoComplete = false
        let writeErrorTransport = NiuBLEProjectionNavigationTransport(channel: writeErrorChannel,
                                                                       timeout: 2)
        try! writeErrorTransport.send(.confirmRequest(throughIndex: 0))
        writeErrorChannel.finishNext(.failure(MockPeerFailure()))
        check(writeErrorTransport.state == .failed(.writeFailed),
              "navigation transport write error fails closed")
        check(!writeErrorTransport.isConnected,
              "navigation transport write error disconnects")

        let staleChannel = MockNavigationChannel()
        let staleTransport = NiuBLEProjectionNavigationTransport(channel: staleChannel,
                                                                 timeout: 2)
        let boundGeneration = staleTransport.sessionToken
        staleChannel.connectionGeneration = boundGeneration &+ 1
        check(!staleTransport.isConnected,
              "navigation transport rejects changed generation")
        do {
            try staleTransport.send(.confirmRequest(throughIndex: 0))
            check(false, "navigation transport stale send rejected")
        } catch let error as NiuBLEProjectionNavigationTransportError {
            check(error == .staleConnection,
                  "navigation transport stale send rejected")
        } catch {
            check(false, "navigation transport stale send unexpected error")
        }

        let limitChannel = MockNavigationChannel()
        limitChannel.maximumWriteLength = 1
        limitChannel.encode = { _ in Data([0x01, 0x02]) }
        let limitTransport = NiuBLEProjectionNavigationTransport(channel: limitChannel,
                                                                 timeout: 2)
        do {
            try limitTransport.send(.confirmRequest(throughIndex: 0))
            check(false, "navigation transport write limit rejected")
        } catch let error as NiuBLEProjectionNavigationTransportError {
            check(error == .writeLimitExceeded(limit: 1),
                  "navigation transport write limit rejected")
        } catch {
            check(false, "navigation transport write limit unexpected error")
        }
        check(limitTransport.state == .failed(.writeLimitExceeded(limit: 1)),
              "navigation transport write limit fails closed")

        let notifyChannel = MockNavigationChannel()
        let notifyTransport = NiuBLEProjectionNavigationTransport(channel: notifyChannel,
                                                                  timeout: 2)
        var deliveredNotifications = 0
        notifyTransport.setNotificationObserver { _ in deliveredNotifications += 1 }
        notifyTransport.deliverNotification(Data([0x01]), generation: boundGeneration)
        check(deliveredNotifications == 1,
              "navigation transport delivers bound notification")
        notifyTransport.deliverNotification(Data([0x02]),
                                            generation: boundGeneration &+ 1)
        check(deliveredNotifications == 1,
              "navigation transport drops stale notification")
        notifyChannel.isReady = false
        notifyTransport.deliverNotification(Data([0x03]), generation: boundGeneration)
        check(deliveredNotifications == 1,
              "navigation transport drops notification after disconnect")

        let timeoutChannel = MockNavigationChannel()
        timeoutChannel.autoComplete = false
        let timeoutTransport = NiuBLEProjectionNavigationTransport(channel: timeoutChannel,
                                                                   timeout: 0.05)
        try! timeoutTransport.send(.confirmRequest(throughIndex: 0))
        let timeoutDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        while timeoutTransport.state != .failed(.timedOut),
              DispatchTime.now().uptimeNanoseconds < timeoutDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        check(timeoutTransport.state == .failed(.timedOut),
              "navigation transport timeout fails closed")
        timeoutTransport.invalidate()
        check(timeoutTransport.state == .closed,
              "navigation transport invalidates")

        #if canImport(UIKit)
        let sourceSize = CGSize(width: 640, height: 480)
        let sourceFormat = UIGraphicsImageRendererFormat()
        sourceFormat.scale = 1
        let source = UIGraphicsImageRenderer(size: sourceSize,
                                             format: sourceFormat).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 480))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 320, y: 0, width: 320, height: 480))
        }
        check(NiuBLEProjectionImageRenderer.render(source)?.size
                == CGSize(width: 345, height: 255),
              "UIKit render is 345x255")
        if let cgImage = source.cgImage {
            let rotated = UIImage(cgImage: cgImage,
                                  scale: 1,
                                  orientation: .right)
            check(NiuBLEProjectionImageRenderer.render(rotated)?.size
                    == CGSize(width: 345, height: 255),
                  "UIKit oriented render is 345x255")
        }
        check(NiuBLEProjectionImageRenderer.render(source)?.scale == 1,
              "UIKit render scale is 1")
        let jpeg50 = NiuBLEProjectionImageRenderer.renderJPEG(source, quality: 0.50)
        check(jpeg50 != nil && (jpeg50?.count ?? 0) >= 2048,
              "UIKit JPEG at 0.50 meets minimum size")
        check(jpeg50?.first == 0xFF && jpeg50?.last == 0xD9,
              "UIKit JPEG has SOI/EOI markers")
        #endif

        // MARK: Navigation sender over the authorized transport (queued writes + ACKs)

        let queueChannel = MockNavigationChannel()
        queueChannel.mtu = 30
        queueChannel.protocolVersion = 21
        queueChannel.maximumWriteLength = 32
        queueChannel.encode = { _ in Data([0x7A]) }
        let queueTransport = NiuBLEProjectionNavigationTransport(channel: queueChannel, timeout: 1)
        let queueSender = try! NiuBLEProjectionSender(
            transport: queueTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 1024,
                                                         chunkGroupSize: 2,
                                                         acknowledgementTimeout: 1)
        )
        let queueData = Data(repeating: 0x41, count: 40)
        try! queueSender.begin(fileData: queueData,
                               width: 4,
                               height: 4,
                               speedKmh: nil,
                               now: 0)
        check(queueSender.state == .awaitingAcknowledgement(expectedIndex: 1, attempt: 0),
              "navigation sender waits for the first group ACK")
        check(queueTransport.pendingWriteCount == 0,
              "navigation transport drains queued writes")
        check(queueChannel.frames.count == 5,
              "navigation sender wrote transfer start, metadata and first group")

        let wrongSessionAck = NiuBLEProjectionAcknowledgement(
            sessionToken: queueTransport.sessionToken &+ 1,
            confirmedThroughIndex: 1
        )
        check(!NiuBLEProjectionAckGate.accepts(wrongSessionAck,
                                               sessionToken: queueTransport.sessionToken,
                                               chunkCount: 4),
              "ACK gate rejects a stale session before the sender sees it")
        let inRangeAck = NiuBLEProjectionAcknowledgement(
            sessionToken: queueTransport.sessionToken,
            confirmedThroughIndex: 1
        )
        check(NiuBLEProjectionAckGate.accepts(inRangeAck,
                                              sessionToken: queueTransport.sessionToken,
                                              chunkCount: 4),
              "ACK gate accepts a bound in-range acknowledgement")
        check(!NiuBLEProjectionAckGate.accepts(
                NiuBLEProjectionAcknowledgement(sessionToken: queueTransport.sessionToken,
                                                confirmedThroughIndex: 4),
                sessionToken: queueTransport.sessionToken,
                chunkCount: 4),
              "ACK gate rejects an out-of-range group")
        check(!NiuBLEProjectionAckGate.accepts(
                NiuBLEProjectionAcknowledgement(sessionToken: queueTransport.sessionToken,
                                                confirmedThroughIndex: 1,
                                                missingIndices: [1, 1]),
                sessionToken: queueTransport.sessionToken,
                chunkCount: 4),
              "ACK gate rejects duplicate missing indices")

        try! queueSender.receive(inRangeAck, now: 1)
        check(queueSender.state == .awaitingAcknowledgement(expectedIndex: 3, attempt: 0),
              "navigation sender advances after a validated ACK")
        try! queueSender.receive(NiuBLEProjectionAcknowledgement(
                                    sessionToken: queueTransport.sessionToken,
                                    confirmedThroughIndex: 3),
                                 now: 2)
        check(queueSender.state == .completed,
              "navigation sender completes after all validated ACKs")

        let deadChannel = MockNavigationChannel()
        deadChannel.isReady = false
        let deadTransport = NiuBLEProjectionNavigationTransport(channel: deadChannel, timeout: 1)
        check(!deadTransport.isConnected,
              "navigation transport reports a missing authorized channel")
        do {
            try deadTransport.send(.confirmRequest(throughIndex: 0))
            check(false, "navigation transport rejects send without a ready channel")
        } catch let error as NiuBLEProjectionNavigationTransportError {
            check(error == .staleConnection,
                  "navigation transport rejects send without a ready channel")
        } catch {
            check(false, "navigation transport unexpected error without a ready channel")
        }

        let failingChannel = MockNavigationChannel()
        failingChannel.encode = { _ in Data([0x01]) }
        failingChannel.completeWithFailure = true
        let failingTransport = NiuBLEProjectionNavigationTransport(channel: failingChannel,
                                                                   timeout: 1)
        let failingSender = try! NiuBLEProjectionSender(
            transport: failingTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 1024,
                                                         chunkGroupSize: 2,
                                                         acknowledgementTimeout: 1)
        )
        var beginFailed = false
        do {
            try failingSender.begin(fileData: Data(repeating: 0x42, count: 40),
                                    width: 4,
                                    height: 4,
                                    speedKmh: nil,
                                    now: 0)
        } catch {
            beginFailed = true
        }
        check(beginFailed, "navigation sender fails closed on a GATT write error")
        check(failingSender.state == .failed(.disconnected),
              "navigation sender observes the closed transport after the GATT write error")
        check(failingTransport.state == .failed(.writeFailed),
              "navigation transport records the GATT write error")

        // MARK: Diagnostic log (bounded, throttled, privacy-preserving)

        var diagnosticLog = NiuBLEDiagnosticLog(capacity: 4, notificationAggregationInterval: 1)
        let logStart = Date(timeIntervalSince1970: 1_700_000_000)
        diagnosticLog.record(.connected(serviceCount: 3), at: logStart)
        diagnosticLog.record(.limits(withResponse: 20, withoutResponse: 182), at: logStart)
        check(diagnosticLog.entryCount == 2, "diagnostic log records events")
        diagnosticLog.record(.notifications(count: 2, bytes: 10),
                             at: logStart.addingTimeInterval(0.2))
        diagnosticLog.record(.notifications(count: 3, bytes: 15),
                             at: logStart.addingTimeInterval(0.4))
        check(diagnosticLog.entryCount == 3, "diagnostic log throttles RX notification bursts")
        check(diagnosticLog.rxPackets == 5 && diagnosticLog.rxBytes == 25,
              "diagnostic log keeps exact throttled RX totals")
        diagnosticLog.flush(at: logStart.addingTimeInterval(0.5))
        check(diagnosticLog.entryCount == 4, "diagnostic log flush emits pending RX")
        if case .notifications(let aggregatedCount, let aggregatedBytes)? = diagnosticLog.entries.last?.event {
            check(aggregatedCount == 3 && aggregatedBytes == 15,
                  "diagnostic log aggregates RX counts")
        } else {
            check(false, "diagnostic log aggregates RX counts")
        }

        diagnosticLog.record(.transmitStart(bytes: 20), at: logStart.addingTimeInterval(0.6))
        diagnosticLog.record(.transmitComplete(bytes: 20, elapsedMilliseconds: 7),
                             at: logStart.addingTimeInterval(0.7))
        diagnosticLog.record(.transmitStart(bytes: 20), at: logStart.addingTimeInterval(0.75))
        diagnosticLog.record(.transmitFailure(bytes: 20, errorCode: 6),
                             at: logStart.addingTimeInterval(0.8))
        check(diagnosticLog.txWrites == 2 && diagnosticLog.txBytes == 40,
              "diagnostic log totals TX writes")
        check(diagnosticLog.txFailures == 1, "diagnostic log totals TX failures")
        diagnosticLog.record(.acknowledgement(group: 29, missing: 0),
                             at: logStart.addingTimeInterval(0.9))
        check(diagnosticLog.acknowledgedGroups == 1, "diagnostic log totals confirmed ACKs")
        check(diagnosticLog.elapsed(at: logStart.addingTimeInterval(2)) == 2,
              "diagnostic log reports elapsed time")

        for code in 0..<10 {
            diagnosticLog.record(.disconnected(code: code), at: logStart.addingTimeInterval(3))
        }
        check(diagnosticLog.entryCount == 4, "diagnostic log stays bounded")
        check(diagnosticLog.droppedCount == 15, "diagnostic log counts dropped entries")
        check(diagnosticLog.entries.map { $0.sequence } ==
                diagnosticLog.entries.map { $0.sequence }.sorted(),
              "diagnostic log keeps sequence order")
        check(diagnosticLog.recentEntries(limit: 2).count == 2,
              "diagnostic log exposes recent entries")

        var orderLog = NiuBLEDiagnosticLog(capacity: 8, notificationAggregationInterval: 10)
        let orderStart = Date(timeIntervalSince1970: 1_700_000_100)
        orderLog.record(.connected(serviceCount: 1), at: orderStart)
        orderLog.record(.notifications(count: 2, bytes: 8),
                        at: orderStart.addingTimeInterval(0.1))
        orderLog.record(.notifications(count: 1, bytes: 4),
                        at: orderStart.addingTimeInterval(0.2))
        orderLog.record(.transmitStart(bytes: 12), at: orderStart.addingTimeInterval(0.3))
        check(orderLog.entryCount == 4,
              "diagnostic log flushes pending RX before a TX event")
        if orderLog.entries.count == 4,
           case .notifications(let burstCount, let burstBytes) = orderLog.entries[2].event,
           case .transmitStart(let firstTX) = orderLog.entries[3].event {
            check(burstCount == 1 && burstBytes == 4 && firstTX == 12,
                  "diagnostic log flushes the pending RX aggregate first")
            check(orderLog.entries[2].timestamp < orderLog.entries[3].timestamp,
                  "diagnostic log preserves RX chronology before TX")
        } else {
            check(false, "diagnostic log flushes the pending RX aggregate first")
        }
        diagnosticLog.clear(at: logStart.addingTimeInterval(10))
        check(diagnosticLog.entryCount == 0
                && diagnosticLog.txWrites == 0
                && diagnosticLog.rxPackets == 0
                && diagnosticLog.acknowledgedGroups == 0,
              "diagnostic log clears entries and totals")
        check(diagnosticLog.elapsed(at: logStart.addingTimeInterval(12)) == 2,
              "diagnostic log restarts elapsed time after clear")

        // MARK: NIU BLE authorization timing and safe diagnostic
        check(NiuKqiAuthTiming.requiresPacing(measuredProtocolVersion: 20, accountProtocolVersion: 21),
              "measured Bluetooth 20 enables handshake pacing")
        check(NiuKqiAuthTiming.requiresPacing(measuredProtocolVersion: nil, accountProtocolVersion: 20),
              "unknown measured version falls back to account Bluetooth 20")
        check(!NiuKqiAuthTiming.requiresPacing(measuredProtocolVersion: 21, accountProtocolVersion: 20),
              "Bluetooth 21 skips handshake pacing")
        check(!NiuKqiAuthTiming.requiresPacing(measuredProtocolVersion: 10, accountProtocolVersion: 20),
              "Bluetooth 10 skips handshake pacing")
        check(!NiuKqiAuthTiming.requiresPacing(measuredProtocolVersion: nil, accountProtocolVersion: 21),
              "unknown measured version does not pace non-20 accounts")
        let listenAt = 1000.0
        check(NiuKqiAuthTiming.remainingFirstFrameDelay(now: 1000, notificationListeningAt: listenAt) == 0.125,
              "first frame waits the full 125 ms from subscription")
        check(abs(NiuKqiAuthTiming.remainingFirstFrameDelay(now: 1000.060,
                                                           notificationListeningAt: listenAt) - 0.065) < 0.0001,
              "first frame waits only the remaining time")
        check(NiuKqiAuthTiming.remainingFirstFrameDelay(now: 1000.125,
                                                       notificationListeningAt: listenAt) == 0,
              "first frame does not repeat a completed wait")
        check(NiuKqiAuthTiming.remainingFirstFrameDelay(now: 1200, notificationListeningAt: nil) == 0.125,
              "first frame waits from now when no subscription timestamp is available")
        check(NiuKqiAuthTiming.remainingSecondFrameDelay(now: 2000, validReplyAt: 2000) == 0.010,
              "second frame waits 10 ms after the valid reply")
        check(abs(NiuKqiAuthTiming.remainingSecondFrameDelay(now: 2000.007, validReplyAt: 2000) - 0.003) < 0.0001,
              "second frame waits the remaining reply interval")
        check(abs(NiuKqiAuthTiming.remainingSecondFrameDelay(now: 2000.010, validReplyAt: 2000)) < 1e-9,
              "second frame does not repeat a completed interval")
        check(NiuKqiAuthTiming.remainingSecondFrameDelay(now: 2000.011, validReplyAt: 2000) == 0,
              "second frame returns zero after 10 ms")
        check(NiuKqiAuthTiming.remainingSecondFrameDelay(now: 2000, validReplyAt: nil) == 0,
              "second frame has no wait before a valid reply")
        check(NiuKqiAuthLogReplyKind.classify(Data([0x01, 0xb4])) == .b4 &&
              NiuKqiAuthLogReplyKind.classify(Data([0x01, 0x94])) == .v94 &&
              NiuKqiAuthLogReplyKind.classify(Data([0x01, 0xd4])) == .d4 &&
              NiuKqiAuthLogReplyKind.classify(Data([0x01, 0xf4])) == .f4 &&
              NiuKqiAuthLogReplyKind.classify(Data([0x01, 0xa3])) == .other,
              "reply kind stays on the safe whitelist")
        let unknownVersionDiagnostic = NiuKqiAuthDiagnostic(
            phase: .preparing,
            accountProtocolVersion: 20,
            measuredProtocolVersion: nil,
            authProtocolVersion: 20,
            binding: .unknown)
        check(unknownVersionDiagnostic.versionState == .unknown,
              "unknown measured version is never reported as matched")
        let unknownVersionText = unknownVersionDiagnostic.localizedText()
        check(unknownVersionText.contains("未知") && !unknownVersionText.contains("匹配"),
              "unknown measured version logs unknown rather than matched")
        var kqiDiagnosticLog = NiuBLEDiagnosticLog(capacity: 8)
        let kqiDiagnostic = NiuKqiAuthDiagnostic(
            phase: .finished,
            accountProtocolVersion: 20,
            measuredProtocolVersion: 20,
            authProtocolVersion: 20,
            binding: .matched,
            subscriptionToFirstFrameMilliseconds: 125,
            writeToReplyMilliseconds: 8,
            replyToSecondFrameMilliseconds: 10,
            replyKind: .b4,
            outcome: .authorized)
        let kqiEvent = NiuBLEDiagnosticLog.Event.kqiAuthorization(kqiDiagnostic)
        kqiDiagnosticLog.record(kqiEvent, at: Date(timeIntervalSince1970: 12))
        check(kqiDiagnosticLog.entries.last?.event == kqiEvent,
              "authorization diagnostic event is recorded safely")
        let kqiLine = kqiDiagnostic.localizedText()
        check(kqiLine.contains("B4") && kqiLine.contains("125") && kqiLine.contains("10"),
              "authorization diagnostic keeps timing and whitelisted reply kind")

        // A display name, shared protocol or matching history cannot grant authorization.
        do {
            let car = "test-vehicle-id"
            let peer = "test-preset-id"
            let target = NiuWheelPairingTarget(nxtHyper: true, accountVersion: 20,
                                               vehicle: car, preset: peer)!
            check(NiuWheelPairingTarget(nxtHyper: false, accountVersion: 20,
                                        vehicle: car, preset: peer) == nil, "NX Pro stays on the original route")
            check(NiuWheelPairingTarget(nxtHyper: true, accountVersion: 21,
                                        vehicle: car, preset: peer) == nil, "v21 accounts are unaffected")
            check(target.requiresCheck(measuredVersion: 20) && !target.requiresCheck(measuredVersion: 21)
                  && !target.requiresCheck(measuredVersion: nil), "only measured v20 needs the extra check")
            func decision(_ bound: String?, _ history: [String: String]) -> NiuWheelPairingEvent {
                target.check(currentVehicle: car, selected: peer, connected: peer, bound: bound, history: history)
            }
            check(decision(nil, [:]) == .needsConfirmation, "unbound must not silently use the active vehicle")
            check(decision(peer, ["other": peer]) == .bound, "live binding takes precedence over old history")
            check(decision("other", [car: peer]) == .conflict, "wrong binding must stop")
            check(decision(nil, [car: peer]) == .previousPair, "previous pair still needs authentication")
            check(decision(nil, [car: "other"]) == .conflict && decision(nil, ["other": peer]) == .conflict,
                  "both directions of a historical mismatch are blocked")
            check(decision(nil, [car: peer, "other": peer]) == .conflict, "ambiguous history is not a match")
            for stale in [nil, "other"] as [String?] {
                check(target.check(currentVehicle: stale, selected: peer, connected: peer,
                                   bound: peer, history: [:]) == .changed, "account changed during scan")
                check(target.check(currentVehicle: car, selected: stale, connected: peer,
                                   bound: peer, history: [:]) == .changed, "preset changed during scan")
                check(target.check(currentVehicle: car, selected: peer, connected: stale,
                                   bound: peer, history: [:]) == .changed, "actual peripheral changed")
            }
            let events: [NiuWheelPairingEvent] = [.bound, .previousPair, .needsConfirmation, .confirmed,
                                                  .skipped, .conflict, .changed, .saved, .saveFailed, .rejected]
            for event in events {
                let line = event.localizedText()
                check(!line.contains(car) && !line.contains(peer), "pairing diagnostics omit identifiers")
                kqiDiagnosticLog.record(.wheelPairing(event), at: Date(timeIntervalSince1970: 13))
                check(kqiDiagnosticLog.entries.last?.event == .wheelPairing(event), "record pairing decision")
            }
        }

        // MARK: Magic wheel typed rotation routing
        let wheelOut = Data([0x5a, 0xa5, 0, 8, 2, 0x43, 0x33, 0xb2, 0x33, 0x34, 0x98, 0x96])
        let wheelIn = Data([0x5a, 0xa5, 0, 8, 2, 0x43, 0x33, 0xb2, 0x33, 0x35, 0x99, 0x96])
        check(NiuWheelDecoder.dashboardNotification(wheelOut) ==
              NiuWheelDecodedCommand(source: .dashboardV21, appCommand: 1), "dashboard zoom out")
        check(NiuWheelDecoder.dashboardNotification(wheelIn) ==
              NiuWheelDecodedCommand(source: .dashboardV21, appCommand: 2), "dashboard zoom in")
        for i in wheelIn.indices {
            var damaged = wheelIn
            damaged[i] ^= 1
            check(NiuWheelDecoder.dashboardNotification(damaged) == nil, "reject corrupted wheel notification")
        }
        var unknownWheel = wheelIn
        unknownWheel[9] = 0x36
        unknownWheel[10] = 0x9a
        check(NiuWheelDecoder.dashboardNotification(unknownWheel) == nil, "unknown rotation code")
        check(NiuWheelDecoder.dashboardNotification(wheelIn.dropLast()) == nil, "truncated rotation")
        let canOut = Data([0x5a, 0xa5, 0, 8, 2, 0x38, 0x33, 0x6b, 0x33, 0x34, 0x46, 0x96])
        let canIn = Data([0x5a, 0xa5, 0, 8, 2, 0x38, 0x33, 0x6b, 0x33, 0x35, 0x47, 0x96])
        check(NiuWheelDecoder.dashboardNotification(canOut) ==
              NiuWheelDecodedCommand(source: .dashboardCAN, appCommand: 1), "CAN zoom out")
        check(NiuWheelDecoder.dashboardNotification(canIn) ==
              NiuWheelDecodedCommand(source: .dashboardCAN, appCommand: 2), "CAN zoom in")
        for i in canIn.indices {
            var damaged = canIn
            damaged[i] = damaged[i] &+ 1
            check(NiuWheelDecoder.dashboardNotification(damaged) == nil, "reject corrupted CAN wheel notification")
        }
        var mismatched = canOut
        mismatched[5] = 0x43; mismatched[6] = 0x33; mismatched[7] = 0xb2; mismatched[8] = 0x33
        check(NiuWheelDecoder.dashboardNotification(mismatched) == nil, "reject mismatched wheel field")
        let hex: (Data) -> String = { data in
            data.map { String(format: "%02X", Int($0)) }.joined(separator: " ")
        }
        let wheelInHex = hex(wheelIn)
        let canOutHex = hex(canOut)
        let hyperClockwise = Data([
            0x01, 0x22, 0x00, 0x7C, 0xE7, 0xA9, 0x55, 0xAF, 0x0F, 0xBE,
            0x37, 0xB4, 0x0F, 0xA3, 0x40, 0x0D, 0x3C, 0x81, 0xB3, 0x5A,
        ])
        let hyperCounterClockwise = Data([
            0x01, 0x22, 0x00, 0x50, 0xC2, 0x7C, 0x41, 0x27, 0xD3, 0xA8,
            0x39, 0xC0, 0xC2, 0x86, 0x10, 0x7D, 0x8E, 0x55, 0x37, 0x7C,
        ])
        check(hyperClockwise.count == 20 && hyperCounterClockwise.count == 20,
              "NXT Hyper compatibility fixtures are complete 20-byte frames")
        check(NiuWheelDecoder.dashboardNotification(hyperClockwise) == nil &&
              NiuWheelDecoder.dashboardNotification(hyperCounterClockwise) == nil,
              "original 12-byte decoder stays unchanged and rejects compatibility frames")
        check(NiuWheelDecoder.nxtHyperCompatibilityNotification(hyperClockwise) ==
              NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility, appCommand: 2),
              "clockwise compatibility frame maps to zoom in / next")
        check(NiuWheelDecoder.nxtHyperCompatibilityNotification(hyperCounterClockwise) ==
              NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility, appCommand: 1),
              "counterclockwise compatibility frame maps to zoom out / previous")
        check(!NiuWheelProtocol.nxtHyperV20Compatibility.isDashboardField &&
              NiuWheelProtocol.nxtHyperV20Compatibility.usesDashboardSessionBinding,
              "compatibility source stays distinct from ordinary/CAN but uses dashboard binding")
        for frame in [hyperClockwise, hyperCounterClockwise] {
            for index in frame.indices {
                var damaged = frame
                damaged[index] ^= 1
                check(NiuWheelDecoder.nxtHyperCompatibilityNotification(damaged) == nil,
                      "any single-byte change rejects compatibility frame")
            }
            var recomputed = frame
            recomputed[9] ^= 1
            recomputed[19] = UInt8(truncatingIfNeeded: recomputed.prefix(19).reduce(0) { $0 + Int($1) })
            check(NiuWheelDecoder.nxtHyperCompatibilityNotification(recomputed) == nil,
                  "changed byte with recomputed-looking trailing byte still rejects")
            check(NiuWheelDecoder.nxtHyperCompatibilityNotification(Data(hyperClockwise.prefix(19))) == nil &&
                  NiuWheelDecoder.nxtHyperCompatibilityNotification(Data(hyperClockwise.prefix(3))) == nil,
                  "prefix-only compatibility frames never match")
            for length in 0..<20 {
                check(NiuWheelDecoder.nxtHyperCompatibilityNotification(Data(frame.prefix(length))) == nil,
                      "truncated compatibility frame never matches")
            }
            var extendedHyper = frame
            extendedHyper.append(0)
            check(NiuWheelDecoder.nxtHyperCompatibilityNotification(extendedHyper) == nil,
                  "extra byte compatibility frame never matches")
            var duplicatedHyper = frame
            duplicatedHyper.append(contentsOf: frame)
            check(NiuWheelDecoder.nxtHyperCompatibilityNotification(duplicatedHyper) == nil,
                  "duplicated compatibility frame never matches")
        }
        let sharedHeaderOnly = Data([UInt8]([0x01, 0x22, 0x00]) + [UInt8](repeating: 0, count: 17))
        check(NiuWheelDecoder.nxtHyperCompatibilityNotification(sharedHeaderOnly) == nil,
              "shared compatibility header alone never matches")
        check(NiuWheelDecoder.nxtHyperCompatibilityNotification(Data([0x01, 0x22, 0x00])) == nil,
              "short shared prefix never matches")
        let secret = Data("SECRET-TOKEN-123".utf8)
        let secretHex = hex(secret)
        let candidate47 = Data([UInt8]([0x5a, 0xa5, 0, 8, 2]) + [UInt8](repeating: 0, count: 40) + [0x80, 0xFF])
        let unknown50 = Data([UInt8]([0x00, 0x80, 0xFF]) + [UInt8](repeating: 0xAA, count: 46) + [0x00])
        check(candidate47.count == 47 && unknown50.count == 50, "raw capture fixtures cover 47/50 byte notifications")
        let capture = NiuWheelCaptureRecorder(capacity: 16, clock: { Date(timeIntervalSince1970: 0) })
        capture.record(value: wheelIn, protocolVersion: 20, canBus: false, notificationState: "监听中")
        check(capture.entries.isEmpty, "capture ignores notifications before manual start")
        capture.updateLiveStatus(connected: false, notificationState: "未连接", protocolVersion: nil, canBus: nil)
        check(capture.liveStatusText.contains("未连接"), "live status distinguishes not connected")
        capture.start()
        check(capture.entries.count == 1 && capture.entries[0].contains("开始抓取"), "capture records start status")
        capture.record(value: wheelIn, protocolVersion: 20, canBus: false, notificationState: "监听中")
        capture.record(value: canOut, protocolVersion: 21, canBus: true, notificationState: "监听中")
        capture.record(value: secret, protocolVersion: 20, canBus: nil, notificationState: "监听中")
        capture.record(value: candidate47, protocolVersion: 20, canBus: false, notificationState: "监听中")
        capture.record(value: unknown50, protocolVersion: 21, canBus: true, notificationState: "监听中")
        capture.updateLiveStatus(connected: true, notificationState: "监听中", protocolVersion: 21, canBus: true)
        check(capture.liveStatusText.contains("监听中") && capture.liveStatusText.contains("v21") &&
              capture.liveStatusText.contains("CAN"), "live status shows listening/GATT/bus")
        check(capture.zoomInCount == 1 && capture.zoomOutCount == 1 && capture.unknownCount == 3,
              "capture counts real ordinary/CAN/unknown notifications")
        check(capture.entries.contains { $0.contains("普通 U16 10 00 7F") && $0.contains("值 2") },
              "capture records safe ordinary field/value")
        check(capture.entries.contains { $0.contains("CAN U16 05 00 38") && $0.contains("值 1") },
              "capture records safe CAN field/value")
        let uiEntries = capture.entries.joined(separator: "\n")
        check(!uiEntries.contains("SECRET-TOKEN-123") && !uiEntries.contains(secretHex) &&
              !uiEntries.contains(" · HEX:") && !uiEntries.contains(wheelInHex) &&
              !uiEntries.contains(canOutHex), "capture entries remain redacted without raw bytes")
        capture.stop()
        let countAfterStop = capture.entries.count
        capture.record(value: wheelIn, protocolVersion: 20, canBus: false, notificationState: "监听中")
        check(capture.entries.last?.contains("停止抓取") == true && capture.entries.count == countAfterStop,
              "capture records stop status and ignores notifications after stop")
        let exported = capture.exportText()
        check(exported.contains("完整原始字节（HEX）") && exported.contains("开始抓取") &&
              exported.contains("停止抓取") && exported.contains("连接状态：已连接") &&
              exported.contains("放大 1") && exported.contains("缩小 1") &&
              exported.contains("未知通知 3") && !exported.contains("SECRET-TOKEN-123"),
              "capture export includes warning, state, counters and no literal payload text")
        let exportedLines = exported.components(separatedBy: "\n")
        check(exportedLines.last == "EOF · 通知 5 条 · 原始字节 137 字节",
              "complete export ends with EOF notification count and total RX bytes")
        check(exported.contains("条目（完整会话导出）：") && !exported.contains("条目（最多"),
              "complete export header omits preview cap")
        check(exportedLines.contains { $0.hasPrefix(capture.entries[1]) && $0.hasSuffix(" · HEX: " + wheelInHex) },
              "known ordinary packet export appends full uppercase HEX to same timestamped line")
        check(exportedLines.contains { $0.hasSuffix(" · HEX: " + canOutHex) },
              "known CAN packet export appends full HEX")
        check(exportedLines.contains { $0.hasSuffix(" · HEX: " + secretHex) },
              "unknown short packet export includes full HEX without truncation")
        check(exportedLines.contains { $0.contains("长度 47 字节") && $0.contains("魔术轮候选帧") && $0.hasSuffix(" · HEX: " + hex(candidate47)) },
              "unknown 47-byte candidate export preserves length/type/timestamp and full HEX")
        check(exportedLines.contains { $0.contains("长度 50 字节") && $0.hasSuffix(" · HEX: " + hex(unknown50)) },
              "unknown 50-byte export preserves zeros/high bytes and full HEX")
        check(exported.contains("00 80 FF") && exported.contains("FF") && exported.contains("AA AA"),
              "raw HEX keeps zero and high bytes uppercase space-separated")
        let emptyExport = NiuWheelCaptureRecorder(capacity: 4).exportText()
        check(emptyExport.contains("已停止") && emptyExport.contains("（暂无）") &&
              emptyExport.contains("说明：仅在手动抓取期间记录真实蓝牙通知。本机测试按钮不计入。") &&
              emptyExport.components(separatedBy: "\n").last == "EOF · 通知 0 条 · 原始字节 0 字节",
              "empty capture exports stopped state with zero EOF counters")
        let zero = NiuWheelCaptureRecorder(capacity: 4)
        zero.start()
        zero.stop()
        let zeroExport = zero.exportText()
        check(zeroExport.contains("放大 0") && zeroExport.contains("缩小 0") &&
              zeroExport.contains("未知通知 0") && zeroExport.contains("开始抓取") &&
              zeroExport.contains("停止抓取") && !zeroExport.contains(" · HEX:") &&
              zeroExport.hasSuffix("EOF · 通知 0 条 · 原始字节 0 字节"), "stopped zero capture still exports")
        let live = NiuWheelCaptureRecorder(capacity: 4, clock: { Date(timeIntervalSince1970: 0) })
        live.start()
        var mutablePayload = Data([0x11, 0x22])
        live.record(value: mutablePayload, protocolVersion: 20, canBus: false, notificationState: "监听中")
        mutablePayload[0] = 0xFF
        live.record(value: Data([0x33, 0x44]), protocolVersion: 20, canBus: false, notificationState: "监听中")
        let wheelCaptureLiveSnapshot = live.exportText()
        check(wheelCaptureLiveSnapshot.contains("抓取中（截至点击导出的快照）") &&
              wheelCaptureLiveSnapshot.contains(" · HEX: 11 22") && !wheelCaptureLiveSnapshot.contains("FF 22") &&
              wheelCaptureLiveSnapshot.hasSuffix("EOF · 通知 2 条 · 原始字节 4 字节"),
              "live export snapshot marks in-progress state and copies mutable payload")
        live.record(value: Data([0x55, 0x66]), protocolVersion: 20, canBus: false, notificationState: "监听中")
        check(wheelCaptureLiveSnapshot.hasSuffix("EOF · 通知 2 条 · 原始字节 4 字节") &&
              !wheelCaptureLiveSnapshot.contains("55 66"), "live export string stays fixed at tap time")
        live.stop()
        let liveStopped = live.exportText()
        check(liveStopped.contains("已停止") && liveStopped.contains(" · HEX: 55 66") &&
              liveStopped.hasSuffix("EOF · 通知 3 条 · 原始字节 6 字节"),
              "stopped export reports stopped state and complete later payloads")
        let bounded = NiuWheelCaptureRecorder(capacity: 16, clock: { Date(timeIntervalSince1970: 0) })
        bounded.start()
        for index in 0..<205 {
            bounded.record(value: Data([UInt8(index), 0xA5]), protocolVersion: 20,
                          canBus: false, notificationState: "监听中")
        }
        bounded.stop()
        let boundedExport = bounded.exportText()
        let boundedLines = boundedExport.components(separatedBy: "\n")
        let hexLines = boundedLines.filter { $0.contains(" · HEX: ") }
        check(bounded.entries.count == 16 && !bounded.entries.joined().contains(" · HEX:"),
              "UI preview keeps only bounded redacted history")
        check(hexLines.count == 205 &&
              hexLines[0].hasSuffix(" · HEX: 00 A5") &&
              hexLines[102].hasSuffix(" · HEX: 66 A5") &&
              hexLines[204].hasSuffix(" · HEX: CC A5"),
              "full session export keeps first/middle/last after UI eviction")
        var orderedFullSession = true
        for index in 0..<205 {
            let expected = String(format: "%02X A5", index)
            if !hexLines[index].hasSuffix(" · HEX: " + expected) {
                orderedFullSession = false
                break
            }
        }
        check(orderedFullSession, "full session export preserves all 205 notifications in order")
        check(bounded.unknownCount == 205 && bounded.zoomInCount == 0 && bounded.zoomOutCount == 0,
              "full session counters match exported notification count")
        check(boundedLines.last == "EOF · 通知 205 条 · 原始字节 410 字节",
              "full session EOF counts notifications and raw bytes only")
        bounded.start()
        let restartedExport = bounded.exportText()
        check(!restartedExport.contains("00 A5") && !restartedExport.contains("CC A5") &&
              restartedExport.contains("放大 0") &&
              restartedExport.hasSuffix("EOF · 通知 0 条 · 原始字节 0 字节"),
              "new manual start clears previous full session without leftovers")

        let hyperCapture = NiuWheelCaptureRecorder(capacity: 8, clock: { Date(timeIntervalSince1970: 0) })
        hyperCapture.start()
        hyperCapture.record(value: hyperClockwise, protocolVersion: 20, canBus: false,
                            notificationState: "监听中", compatibilityEligible: false)
        hyperCapture.record(value: hyperCounterClockwise, protocolVersion: 20, canBus: false,
                            notificationState: "监听中", compatibilityEligible: true)
        check(hyperCapture.zoomInCount == 0 && hyperCapture.zoomOutCount == 1 &&
              hyperCapture.unknownCount == 1,
              "compatibility capture counts only eligible compatibility frames")
        check(hyperCapture.entries.contains { $0.contains("NXT Hyper v20 兼容帧") && $0.contains("值 1") } &&
              !hyperCapture.entries.joined().contains("普通 U16") &&
              !hyperCapture.entries.joined().contains("CAN U16") &&
              !hyperCapture.entries.joined().contains("HEX"),
              "eligible compatibility hit is labelled distinctly and UI stays redacted")
        var damagedHyper = hyperClockwise
        damagedHyper[4] ^= 1
        hyperCapture.record(value: damagedHyper, protocolVersion: 20, canBus: false,
                            notificationState: "监听中", compatibilityEligible: true)
        let hyperCaptureExport = hyperCapture.exportText()
        let hyperCaptureLines = hyperCaptureExport.components(separatedBy: "\n")
        check(hyperCaptureLines.contains { $0.hasSuffix(" · HEX: " + hex(hyperClockwise)) } &&
              hyperCaptureLines.contains { $0.hasSuffix(" · HEX: " + hex(hyperCounterClockwise)) } &&
              hyperCaptureLines.last == "EOF · 通知 3 条 · 原始字节 60 字节",
              "compatibility capture keeps complete raw bytes in manual export")
        check(hyperCapture.unknownCount == 2 && hyperCapture.zoomOutCount == 1,
              "damaged compatibility frame remains an unknown notification")

        let wheelSuite = "CarWithin.NiuWheelSmoke"
        if let wheelDefaults = UserDefaults(suiteName: wheelSuite) {
            wheelDefaults.removePersistentDomain(forName: wheelSuite)
            check(NiuWheelSettings.load(defaults: wheelDefaults).enabled, "magic wheel defaults on")
            check(NiuWheelSettings.load(defaults: wheelDefaults).mapZoomEnabled, "wheel map zoom defaults on")
            NiuWheelSettings(enabled: false, invert: false).save(defaults: wheelDefaults, output: 63)
            check(NiuWheelSettings.load(defaults: wheelDefaults, output: 63).enabled == false,
                  "explicitly disabled wheel stays off")
            NiuWheelSettings(enabled: true, invert: true, mapZoomEnabled: false).save(defaults: wheelDefaults, output: 63)
            wheelDefaults.set(false, forKey: NiuWheelSettings.enabledKey())
            wheelDefaults.set(true, forKey: NiuWheelSettings.enabledKey())
            let storedWheel = NiuWheelSettings.load(defaults: wheelDefaults, output: 63)
            check(!storedWheel.mapZoomEnabled, "wheel toggle preserves disabled map zoom")
            check(storedWheel.enabled && storedWheel.invert,
                  "wheel enable/invert persist per output")
            check(NiuWheelSettings.load(defaults: wheelDefaults, output: 64) == NiuWheelSettings(),
                  "wheel settings are per output")
            check(!NiuWheelSettings.load(defaults: wheelDefaults, output: 63).nxtHyperCompatibility,
                  "explicitly saved compatibility false stays off")
            wheelDefaults.removeObject(forKey: NiuWheelSettings.compatibilityKey(output: 63))
            check(!NiuWheelSettings.load(defaults: wheelDefaults, output: 63).nxtHyperCompatibility,
                  "unscoped compatibility default stays off")
            let defaultedWheel = NiuWheelSettings.load(defaults: wheelDefaults, output: 63,
                                                       nxtHyperCompatibilityDefault: true)
            check(defaultedWheel.nxtHyperCompatibility &&
                  NiuWheelCompatibilityGate.allows(output: 63, protocolVersion: 20,
                                                   isWheelAuxiliaryConnection: true,
                                                   settings: defaultedWheel),
                  "missing compatibility key defaults on for NXT Hyper 2024 scope")
            check(!NiuWheelSettings.load(defaults: wheelDefaults, output: 203,
                                         nxtHyperCompatibilityDefault: true).nxtHyperCompatibility,
                  "NXT Hyper compatibility default never enables the BLE image output")
            check(NiuWheelSettings.compatibilityKey(output: 203) !=
                  NiuWheelSettings.compatibilityKey(output: 63),
                  "compatibility key remains per output")
            NiuWheelSettings(enabled: true, invert: true, mapZoomEnabled: false,
                             nxtHyperCompatibility: true).save(defaults: wheelDefaults, output: 63)
            let compatibleWheel = NiuWheelSettings.load(defaults: wheelDefaults, output: 63)
            check(compatibleWheel.nxtHyperCompatibility && compatibleWheel.enabled,
                  "compatibility opt-in persists only for its output")
            check(!NiuWheelSettings.load(defaults: wheelDefaults, output: 203,
                                         nxtHyperCompatibilityDefault: true).nxtHyperCompatibility,
                  "compatibility opt-in never leaks to the BLE image output")
            wheelDefaults.set(false, forKey: NiuWheelSettings.compatibilityKey(output: 63))
            check(!NiuWheelSettings.load(defaults: wheelDefaults, output: 63,
                                         nxtHyperCompatibilityDefault: true).nxtHyperCompatibility,
                  "explicitly saved compatibility false wins over the NXT Hyper default")
            check(NiuWheelSettings.rotationTitle(clockwise: true) == "顺时针旋钮" &&
                  NiuWheelSettings.rotationTitle(clockwise: false) == "逆时针旋钮",
                  "wheel labels are independent of volume gestures")
            check(NiuWheelSettings.rotationTitle(clockwise: true, doubled: true) == "顺时针旋钮两次" &&
                  NiuWheelSettings.rotationTitle(clockwise: false, doubled: true) == "逆时针旋钮两次",
                  "wheel twice labels are independent of volume gestures")
            wheelDefaults.removePersistentDomain(forName: wheelSuite)
        } else {
            check(false, "wheel defaults suite")
        }

        var rotationRecognizer = NiuWheelDoubleRotationRecognizer()
        check(rotationRecognizer.input(.next, at: 0).isEmpty &&
              rotationRecognizer.deadline == NiuWheelDoubleRotationRecognizer.stepWindow,
              "single rotation waits before firing")
        check(rotationRecognizer.tick(at: 0.5) == [.single(.next)],
              "single rotation fires after the step window")
        check(rotationRecognizer.input(.next, at: 1).isEmpty &&
              rotationRecognizer.input(.next, at: 1.1).isEmpty &&
              rotationRecognizer.tick(at: 1.6) == [.double(.next)],
              "two quick same-direction rotations trigger one double")
        rotationRecognizer.reset()
        check(rotationRecognizer.input(.previous, at: 2).isEmpty &&
              rotationRecognizer.tick(at: 2.5) == [.single(.previous)] &&
              rotationRecognizer.input(.previous, at: 2.9).isEmpty &&
              rotationRecognizer.tick(at: 3.4) == [.single(.previous)],
              "a long pause between rotations never forms a double")
        rotationRecognizer.reset()
        var continuous: [NiuWheelRotationOutput] = []
        var continuousAt = 4.0
        for _ in 0..<20 {
            continuous.append(contentsOf: rotationRecognizer.input(.next, at: continuousAt))
            continuousAt += 0.09
        }
        continuous.append(contentsOf: rotationRecognizer.tick(at: continuousAt + 0.5))
        check(!continuous.contains(.double(.next)) && !continuous.contains(.double(.previous)) &&
              continuous.count == 19, "continuous spinning never triggers double rotation")
        rotationRecognizer.reset()
        check(rotationRecognizer.input(.next, at: 8).isEmpty &&
              rotationRecognizer.input(.next, at: 8.1).isEmpty &&
              rotationRecognizer.input(.next, at: 8.2) == [.single(.next), .single(.next)],
              "a third rotation cancels the double gesture and flushes two singles")
        rotationRecognizer.reset()
        check(rotationRecognizer.input(.next, at: 9).isEmpty &&
              rotationRecognizer.input(.next, at: 9.1).isEmpty &&
              rotationRecognizer.input(.previous, at: 9.2)
                == [.single(.next), .single(.next)] &&
              rotationRecognizer.tick(at: 9.7) == [.single(.previous)],
              "direction reversal cancels the double gesture")

        let wheel = NiuWheelRouter(settings: NiuWheelSettings(enabled: true))
        check(wheel.handle(NiuWheelDecodedCommand(source: .dbPngV3, appCommand: 2)) == .noBusinessSession,
              "wheel distinguishes a missing business session")
        wheel.bindBusinessSession()
        check(wheel.handle(NiuWheelDecodedCommand(source: .dbPngV4, appCommand: 2))
                == .rotated(direction: .next, source: .vehicle),
              "db_app_cmd 2 rotates up (zoom in)")
        check(wheel.handle(NiuWheelDecodedCommand(source: .dbPngV3, appCommand: 1))
                == .rotated(direction: .previous, source: .vehicle),
              "db_app_cmd 1 rotates down (zoom out)")
        for ignored in [0, 3, 4, 5, 255, -1] {
            check(wheel.handle(NiuWheelDecodedCommand(source: .dbPngV3, appCommand: ignored))
                    == .ignoredNonRotation,
                  "wheel ignores non-rotation value \(ignored)")
        }
        wheel.update(settings: NiuWheelSettings(enabled: true, invert: true))
        check(wheel.handle(NiuWheelDecodedCommand(source: .dbPngV3, appCommand: 2))
                == .rotated(direction: .previous, source: .vehicle),
              "invert swaps the zoom-in direction")
        check(wheel.handleLocalTest(.next) == .rotated(direction: .previous, source: .localTest),
              "local wheel test uses the same inverted mapping")
        wheel.update(settings: NiuWheelSettings(enabled: false, invert: true))
        check(wheel.handle(NiuWheelDecodedCommand(source: .dbPngV3, appCommand: 2)) == .disabled,
              "disabled magic wheel ignores rotation")
        wheel.unbindBusinessSession()
        wheel.update(settings: NiuWheelSettings(enabled: true, invert: false))
        check(wheel.handle(NiuWheelDecodedCommand(source: .dbPngV3, appCommand: 1)) == .noBusinessSession,
              "unbound wheel keeps rejecting rotations")
        check(wheel.counters.rejectedWithoutSession >= 2, "wheel counts unbound rotations")
        check(wheel.counters.localTestDispatches == 1, "wheel counts local test dispatches separately")

        // MARK: NXT Hyper v20 compatibility routing
        let compatibilityDefaults = NiuWheelSettings()
        check(!compatibilityDefaults.nxtHyperCompatibility,
              "neutral wheel settings keep compatibility off")
        check(!NiuWheelCompatibilityGate.allows(output: 63, protocolVersion: 20,
                                                 isWheelAuxiliaryConnection: true,
                                                 settings: compatibilityDefaults),
              "compatibility gate rejects disabled compatibility settings")
        let compatibilityOn = NiuWheelSettings(enabled: true, nxtHyperCompatibility: true)
        check(NiuWheelCompatibilityGate.allows(output: 63, protocolVersion: 20,
                                               isWheelAuxiliaryConnection: true,
                                               settings: compatibilityOn),
              "compatibility gate allows exact NIU Wi-Fi auxiliary v20 scope")
        check(!NiuWheelCompatibilityGate.allows(output: 203, protocolVersion: 20,
                                                isWheelAuxiliaryConnection: true,
                                                settings: compatibilityOn) &&
              !NiuWheelCompatibilityGate.allows(output: 63, protocolVersion: 21,
                                                isWheelAuxiliaryConnection: true,
                                                settings: compatibilityOn) &&
              !NiuWheelCompatibilityGate.allows(output: 63, protocolVersion: nil,
                                                isWheelAuxiliaryConnection: true,
                                                settings: compatibilityOn) &&
              !NiuWheelCompatibilityGate.allows(output: 63, protocolVersion: 20,
                                                isWheelAuxiliaryConnection: false,
                                                settings: compatibilityOn) &&
              !NiuWheelCompatibilityGate.allows(output: 63, protocolVersion: 20,
                                                isWheelAuxiliaryConnection: true,
                                                settings: NiuWheelSettings(enabled: false,
                                                                           nxtHyperCompatibility: true)),
              "compatibility gate rejects wrong output/version/session/master switch")
        let compatibilityRouter = NiuWheelRouter(settings: compatibilityDefaults)
        compatibilityRouter.bindBusinessSession()
        check(compatibilityRouter.handle(NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                                                appCommand: 2)) == .disabled,
              "disabled compatibility mode ignores compatibility rotation")
        compatibilityRouter.update(settings: compatibilityOn)
        for _ in 0..<10 {
            check(compatibilityRouter.handle(NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                                                    appCommand: 2)) ==
                  .rotated(direction: .next, source: .vehicle),
                  "clockwise compatibility rotation maps to next focus / zoom in")
        }
        for _ in 0..<10 {
            check(compatibilityRouter.handle(NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                                                    appCommand: 1)) ==
                  .rotated(direction: .previous, source: .vehicle),
                  "counterclockwise compatibility rotation maps to previous focus / zoom out")
        }
        compatibilityRouter.update(settings: NiuWheelSettings(enabled: true, invert: true,
                                                              nxtHyperCompatibility: true))
        check(compatibilityRouter.handle(NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                                                appCommand: 2)) ==
              .rotated(direction: .previous, source: .vehicle) &&
              compatibilityRouter.handle(NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                                                appCommand: 1)) ==
              .rotated(direction: .next, source: .vehicle),
              "compatibility rotation reuses the existing invert exactly once")
        compatibilityRouter.update(settings: NiuWheelSettings(enabled: false, invert: false,
                                                              nxtHyperCompatibility: true))
        check(compatibilityRouter.handle(NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                                                appCommand: 2)) == .disabled,
              "compatibility rotation requires the master wheel switch")
        compatibilityRouter.update(settings: compatibilityDefaults)
        compatibilityRouter.unbindBusinessSession()
        let normalRouter = NiuWheelRouter(settings: compatibilityDefaults)
        normalRouter.bindBusinessSession()
        check(normalRouter.handle(NiuWheelDecodedCommand(source: .dbPngV3, appCommand: 2)) ==
              .rotated(direction: .next, source: .vehicle) &&
              normalRouter.handle(NiuWheelDecodedCommand(source: .dashboardV21, appCommand: 1)) ==
              .rotated(direction: .previous, source: .vehicle),
              "ordinary/D-png wheel routing remains unchanged with compatibility off")
        check(normalRouter.handle(NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                                         appCommand: 2)) == .disabled,
              "router rejects compatibility source when compatibility is disabled")

        // MARK: Adaptive navigation image profile

        let imageProfile = NiuAdaptiveNavigationImageProfile()
        check(imageProfile.width == 345 && imageProfile.height == 255
                && imageProfile.centerCrop && imageProfile.chunkGroupSize == 30
                && imageProfile.maximumFileBytes == NiuAdaptiveNavigationImageProfile.maximumImageBytes,
              "adaptive navigation image profile defaults")
        check(NiuAdaptiveNavigationImageProfile.maximumImageBytes == 9 * 1024,
              "adaptive navigation image cap is 9 KiB")
        check(NiuAdaptiveNavigationImageProfile.firstImageQuality == 0.40
                && NiuAdaptiveNavigationImageProfile.subsequentImageQuality == 0.60,
              "adaptive navigation image quality starts")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 247, protocolVersion: 10) == 231,
              "task MTU 247 v10 -> 231 usable bytes")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 247, protocolVersion: 20) == 231,
              "task MTU 247 v20 -> 231 usable bytes")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 247, protocolVersion: 21) == 227,
              "task MTU 247 v2.1 -> 227 usable bytes")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 247, protocolVersion: 21, userLimit: 100) == 100,
              "user payload limit caps the task budget")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 20, protocolVersion: 21) == nil,
              "nonpositive usable bytes are rejected")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 247, protocolVersion: 20, userLimit: -1) == nil,
              "negative user limit is rejected")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 247, protocolVersion: 30) == nil,
              "unsupported protocol is rejected")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 1000, protocolVersion: 21) == 494,
              "v21 conservative payload cap applies")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 1000, protocolVersion: 20) == 501,
              "legacy payload cap is not lowered by the v21 conservative cap")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 1000, protocolVersion: 21,
                                                             userLimit: 300) == 300,
              "user payload limit still caps v21")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 1000, protocolVersion: 21,
                                                             gattWriteLimit: 500) == 485,
              "observed GATT write length still caps v21 after framing overhead")
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 517, protocolVersion: 21) == 494,
              "v21 framing stays capped at 494 payload bytes above MTU 512")
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 517, protocolVersion: 20) == 501,
              "legacy framing keeps 501 payload bytes")
        for highMTU in [513, 517, 1000] {
            check(NiuBLEProjectionFraming.payloadBudget(mtu: highMTU, protocolVersion: 20) == 501 &&
                  NiuBLEProjectionFraming.payloadBudget(mtu: highMTU, protocolVersion: 21) == 494,
                  "ATT MTU above 23 is capped at 512 before -11/-18 deductions")
        }
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 512, protocolVersion: 20) == 501 &&
              NiuBLEProjectionFraming.payloadBudget(mtu: 512, protocolVersion: 21) == 494,
              "ATT MTU 512 yields full 501/494 payload ceilings")
        check(imageProfile.acknowledgementGroupCount(chunkCount: 61) == 3,
              "grouping is 30 chunks plus the last partial group")
        check(imageProfile.acknowledgementGroupCount(chunkCount: 30) == 1
                && imageProfile.acknowledgementGroupCount(chunkCount: 31) == 2,
              "group boundary checks")
        check(imageProfile.acknowledgementGroupCount(chunkCount: 29) == 1
                && imageProfile.acknowledgementGroupCount(chunkCount: 30) == 1
                && imageProfile.acknowledgementGroupCount(chunkCount: 31) == 2,
              "group boundaries at 29, 30 and 31 chunks")
        check(imageProfile.chunkCount(byteLength: 5000, mtuSize: 247, protocolVersion: 21) == 23,
              "profile chunk count uses the 227-byte payload")
        check((try? imageProfile.configuration(mtuSize: 247, protocolVersion: 21))?.explicitPayloadBudget == 227,
              "profile configuration passes the exact budget once")
        do {
            _ = try imageProfile.configuration(mtuSize: 10, protocolVersion: 21)
            check(false, "profile configuration rejects a nonpositive budget")
        } catch let error as NiuBLEProjectionError {
            check(error == .invalidTransport, "profile configuration rejects a nonpositive budget")
        } catch {
            check(false, "profile configuration unexpected error")
        }

        let profileSuite = "CarWithin.NiuImageProfileSmoke"
        if let profileDefaults = UserDefaults(suiteName: profileSuite) {
            profileDefaults.removePersistentDomain(forName: profileSuite)
            var customizedProfile = imageProfile
            customizedProfile.userPayloadLimit = 120
            customizedProfile.chunkGroupSize = 12
            customizedProfile.save(defaults: profileDefaults)
            check(NiuAdaptiveNavigationImageProfile.load(defaults: profileDefaults) == customizedProfile,
                  "image profile persists")
            profileDefaults.removePersistentDomain(forName: profileSuite)
        } else {
            check(false, "image profile defaults suite")
        }

        // MARK: Deterministic adaptive JPEG quality search (injected encoder)

        let immediate = NiuAdaptiveNavigationJPEG.encode(maximumBytes: 9 * 1024,
                                                         initialQuality: 0.40) { quality in
            Data(repeating: 0x11, count: Int((quality * 20_000).rounded()))
        }
        if case .encoded(let data, let quality, let iterations) = immediate {
            check(data.count <= 9 * 1024 && abs(quality - 0.40) < 0.0001 && iterations == 1,
                  "adaptive JPEG keeps the initial quality when it fits")
        } else {
            check(false, "adaptive JPEG keeps the initial quality when it fits")
        }

        let searched = NiuAdaptiveNavigationJPEG.encode(maximumBytes: 9 * 1024,
                                                        initialQuality: 0.60) { quality in
            Data(repeating: 0x22, count: Int((quality * 30_000).rounded()))
        }
        if case .encoded(let data, let quality, let iterations) = searched {
            check(data.count <= 9 * 1024,
                  "adaptive JPEG never returns an oversized result")
            check(quality > 0.01 && quality < 0.60,
                  "adaptive JPEG shrinks below the starting quality")
            check(abs(quality - (9.0 * 1024.0 / 30_000.0)) < 0.03,
                  "adaptive JPEG retains the highest fitting quality")
            check(iterations <= NiuAdaptiveNavigationImageProfile.maximumQualityIterations,
                  "adaptive JPEG search respects the iteration cap")
        } else {
            check(false, "adaptive JPEG search succeeds within the cap")
        }

        let fallback = NiuAdaptiveNavigationJPEG.encode(maximumBytes: 300,
                                                        initialQuality: 0.60) { quality in
            Data(repeating: 0x33, count: Int((quality * 30_000).rounded()))
        }
        if case .encoded(let data, let quality, _) = fallback {
            check(data.count <= 300 && abs(quality - 0.01) < 1e-9,
                  "adaptive JPEG uses the minimum-quality final fallback")
        } else {
            check(false, "adaptive JPEG uses the minimum-quality final fallback")
        }

        let impossible = NiuAdaptiveNavigationJPEG.encode(maximumBytes: 50,
                                                          initialQuality: 0.40) { quality in
            Data(repeating: 0x44, count: Int((quality * 30_000).rounded()) + 100)
        }
        if case .failed(let iterations, let lastBytes) = impossible {
            check(iterations <= NiuAdaptiveNavigationImageProfile.maximumQualityIterations + 1,
                  "adaptive JPEG failure respects the iteration cap plus fallback")
            check(lastBytes > 50, "adaptive JPEG failure reports the oversized attempt")
        } else {
            check(false, "adaptive JPEG fails explicitly when even 0.01 is too large")
        }

        let nilEncoder = NiuAdaptiveNavigationJPEG.encode(maximumBytes: 9 * 1024,
                                                          initialQuality: 0.40) { _ in nil }
        if case .failed = nilEncoder {
            check(true, "adaptive JPEG fails explicitly when the encoder returns nil")
        } else {
            check(false, "adaptive JPEG fails explicitly when the encoder returns nil")
        }

        // MARK: JPEG header inspector and bounded non-4:2:0 retry

        let comps420: [(UInt8, UInt8, UInt8)] = [(1, 0x22, 0), (2, 0x11, 1), (3, 0x11, 1)]
        let comps422: [(UInt8, UInt8, UInt8)] = [(1, 0x21, 0), (2, 0x11, 1), (3, 0x11, 1)]
        let comps444: [(UInt8, UInt8, UInt8)] = [(1, 0x11, 0), (2, 0x11, 1), (3, 0x11, 1)]

        let jpeg420 = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255),
            expectedWidth: 345, expectedHeight: 255)
        check(jpeg420.isHeaderValid && jpeg420.isCompatible && !jpeg420.isAdvisoryOnly
                && jpeg420.frame == .baseline && jpeg420.precision == 8
                && jpeg420.componentCount == 3 && jpeg420.sampling == .yuv420
                && jpeg420.width == 345 && jpeg420.height == 255
                && jpeg420.reason == nil && jpeg420.warning == nil,
              "baseline 345x255 4:2:0 header is compatible")
        check(jpeg420.detail.contains("基线 SOF0") && jpeg420.detail.contains("4:2:0")
                && jpeg420.detail.contains("Y 2×2 / Cb 1×1 / Cr 1×1")
                && jpeg420.detail.contains("文件 345×255 / 配置 345×255"),
              "4:2:0 detail shows SOF, sampling, dimensions and both size values")

        let jpegWithSegments = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(
                width: 345, height: 255,
                appSegments: [
                    (0xE0, [0x4A, 0x46, 0x49, 0x46, 0x00]),
                    (0xDB, [0x00, 0x01, 0x02, 0x03]),
                    (0xC4, [0x00, 0xAA, 0xBB]),
                    (0xFE, [0x63, 0x6F, 0x6D])
                ]),
            expectedWidth: 345, expectedHeight: 255)
        check(jpegWithSegments.isHeaderValid && jpegWithSegments.isCompatible,
              "APP/DQT/DHT/COM segments are length-skipped safely")

        let jpeg422 = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255, components: comps422),
            expectedWidth: 345, expectedHeight: 255)
        check(jpeg422.isHeaderValid && !jpeg422.isCompatible
                && jpeg422.sampling == .yuv422
                && jpeg422.detail.contains("4:2:2")
                && jpeg422.reason?.contains("4:2:2") == true
                && jpeg422.reason?.contains("4:2:0") == true,
              "4:2:2 standard header is reported in Chinese as incompatible")

        let jpeg444 = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255, components: comps444),
            expectedWidth: 345, expectedHeight: 255)
        check(jpeg444.isHeaderValid && !jpeg444.isCompatible
                && jpeg444.sampling == .yuv444
                && jpeg444.detail.contains("4:4:4")
                && jpeg444.reason?.contains("4:4:4") == true,
              "4:4:4 standard header is reported in Chinese as incompatible")

        let jpegProgressive = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255, frameMarker: 0xC2),
            expectedWidth: 345, expectedHeight: 255)
        check(jpegProgressive.isHeaderValid && !jpegProgressive.isCompatible
                && jpegProgressive.frame == .progressive
                && jpegProgressive.detail.contains("渐进 SOF2")
                && jpegProgressive.reason?.contains("渐进") == true
                && jpegProgressive.verdict.contains("不兼容"),
              "progressive SOF2 is reported in Chinese as incompatible")

        let withAPP = Self.makeSyntheticJPEG(
            width: 345, height: 255,
            appSegments: [(0xE0, [0x4A, 0x46, 0x49, 0x46, 0x00])])
        var malformedLength = withAPP
        malformedLength[4] = 0xFF
        malformedLength[5] = 0xFF
        let badLength = NiuBLEJPEGInspector.inspect(
            malformedLength, expectedWidth: 345, expectedHeight: 255)
        check(!badLength.isHeaderValid && !badLength.isCompatible
                && badLength.reason != nil && badLength.detail.contains("无效"),
              "malformed APP length is invalid and incompatible")

        let truncatedHeader = NiuBLEJPEGInspector.inspect(
            Data(withAPP.prefix(10)), expectedWidth: 345, expectedHeight: 255)
        check(!truncatedHeader.isHeaderValid && !truncatedHeader.isCompatible
                && truncatedHeader.detail.contains("无效"),
              "truncated header is invalid and incompatible")

        let missingEOI = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255, includeEOI: false),
            expectedWidth: 345, expectedHeight: 255)
        check(!missingEOI.isHeaderValid && !missingEOI.isCompatible
                && missingEOI.reason?.contains("EOI") == true,
              "missing EOI is invalid and incompatible")

        let missingSOS = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255, includeSOS: false),
            expectedWidth: 345, expectedHeight: 255)
        check(!missingSOS.isHeaderValid && !missingSOS.isCompatible
                && missingSOS.reason?.contains("SOS") == true,
              "missing SOS is invalid and incompatible")

        let header400 = Self.makeSyntheticJPEG(width: 400, height: 300)
        let mismatch = NiuBLEJPEGInspector.inspect(
            header400, expectedWidth: 345, expectedHeight: 255)
        check(mismatch.isHeaderValid && !mismatch.isCompatible
                && mismatch.reason?.contains("尺寸不一致") == true
                && mismatch.reason?.contains("400×300") == true
                && mismatch.reason?.contains("345×255") == true
                && mismatch.detail.contains("文件 400×300 / 配置 345×255"),
              "inconsistent dimensions are never compatible and show both sizes")

        let custom = NiuBLEJPEGInspector.inspect(
            header400, expectedWidth: 400, expectedHeight: 300)
        check(custom.isHeaderValid && custom.isCompatible && custom.isAdvisoryOnly
                && custom.reason == nil
                && custom.warning?.contains("自定义尺寸") == true
                && custom.warning?.contains("345×255") == true,
              "valid custom resolution stays usable with advisory only")

        let duplicateSOF = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(
                width: 345, height: 255,
                components: [(1, 0x22, 0), (1, 0x11, 1), (3, 0x11, 1)]),
            expectedWidth: 345, expectedHeight: 255)
        check(!duplicateSOF.isHeaderValid && !duplicateSOF.isCompatible
                && duplicateSOF.reason?.contains("重复") == true,
              "duplicate SOF component IDs are invalid")

        let unknownSelector = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255,
                                   scanSelectors: [1, 2, 9]),
            expectedWidth: 345, expectedHeight: 255)
        check(!unknownSelector.isHeaderValid && !unknownSelector.isCompatible
                && unknownSelector.reason?.contains("SOS") == true,
              "SOS component selector missing from SOF is invalid")

        let duplicateSelector = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255,
                                   scanSelectors: [1, 1, 3]),
            expectedWidth: 345, expectedHeight: 255)
        check(!duplicateSelector.isHeaderValid && !duplicateSelector.isCompatible
                && duplicateSelector.reason?.contains("重复") == true,
              "duplicate SOS component selectors are invalid")

        let incompleteSelectorCount = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255, scanSelectors: [1]),
            expectedWidth: 345, expectedHeight: 255)
        check(!incompleteSelectorCount.isHeaderValid && !incompleteSelectorCount.isCompatible
                && incompleteSelectorCount.reason?.contains("分量数") == true,
              "baseline scan must select every SOF component")

        let invalidScanFieldFixtures: [(String, Data)] = [
            ("Ss", Self.makeSyntheticJPEG(width: 345, height: 255, scanSS: 1)),
            ("Se", Self.makeSyntheticJPEG(width: 345, height: 255, scanSE: 62)),
            ("AhAl", Self.makeSyntheticJPEG(width: 345, height: 255, scanAhAl: 0x10))
        ]
        for (label, fixture) in invalidScanFieldFixtures {
            let result = NiuBLEJPEGInspector.inspect(
                fixture, expectedWidth: 345, expectedHeight: 255)
            check(!result.isHeaderValid && !result.isCompatible
                    && result.reason?.contains("扫描参数") == true,
                  "baseline scan field \(label) must be 0/63/0")
        }

        let emptyScan = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255,
                                   trailingScanBytes: []),
            expectedWidth: 345, expectedHeight: 255)
        check(!emptyScan.isHeaderValid && !emptyScan.isCompatible
                && emptyScan.reason?.contains("扫描") == true,
              "baseline scan with immediate EOI is invalid")

        let trailingEOI = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 345, height: 255,
                                   trailingAfterEOI: [0xAA, 0xFF, 0xD9]),
            expectedWidth: 345, expectedHeight: 255)
        check(!trailingEOI.isHeaderValid && !trailingEOI.isCompatible
                && trailingEOI.reason?.contains("EOI") == true,
              "trailing data beyond EOI is invalid")

        let customProgressive = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 400, height: 300, frameMarker: 0xC2),
            expectedWidth: 400, expectedHeight: 300)
        check(customProgressive.isHeaderValid && !customProgressive.isCompatible
                && customProgressive.reason?.contains("渐进") == true,
              "custom dimensions do not relax SOF0 baseline requirement")

        let custom12Bit = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 400, height: 300, precision: 12),
            expectedWidth: 400, expectedHeight: 300)
        check(custom12Bit.isHeaderValid && !custom12Bit.isCompatible
                && custom12Bit.reason?.contains("12 位") == true,
              "custom dimensions do not relax 8-bit requirement")

        let customGray = NiuBLEJPEGInspector.inspect(
            Self.makeSyntheticJPEG(width: 400, height: 300,
                                   components: [(1, 0x11, 0)]),
            expectedWidth: 400, expectedHeight: 300)
        check(customGray.isHeaderValid && !customGray.isCompatible
                && customGray.reason?.contains("1 分量") == true,
              "custom dimensions do not relax 3-component requirement")

        let fakeHeader = Self.makeSyntheticJPEG(width: 345, height: 255)
        let appPayload = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00] + [UInt8](fakeHeader)
        let fakeAPP = Self.makeSyntheticJPEG(
            width: 345, height: 255,
            components: comps444,
            appSegments: [(0xE1, appPayload)])
        let embedded = NiuBLEJPEGInspector.inspect(
            fakeAPP, expectedWidth: 345, expectedHeight: 255)
        check(embedded.isHeaderValid && embedded.sampling == .yuv444
                && !embedded.isCompatible
                && embedded.width == 345 && embedded.height == 255,
              "APP/EXIF contents are skipped so an embedded fake header cannot mask sampling")

        let retry420 = Self.makeSyntheticJPEG(width: 345, height: 255)
        let retry422 = Self.makeSyntheticJPEG(width: 345, height: 255,
                                              components: comps422)
        var retryCalls = 0
        var retryQualities: [Double] = []
        let adopted = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
            initialData: retry422,
            initialQuality: 0.40,
            initialIterations: 4,
            expectedWidth: 345,
            expectedHeight: 255,
            maximumBytes: 9000,
            encoder: { quality in
                retryCalls += 1
                retryQualities.append(quality)
                return retry420
            })
        check(retryCalls == 1 && adopted.retried && adopted.adoptedRetry,
              "non-4:2:0 makes exactly one retry and adopts a confirmed 4:2:0 result")
        if let quality = retryQualities.first {
            check(quality <= 0.40 * 0.8 + 1e-9 && quality < 0.40,
                  "retry quality is bounded to at most 80% and lower than current")
        } else {
            check(false, "retry quality was recorded")
        }
        check(adopted.jpegData == retry420 && adopted.inspection.isCompatible
                && adopted.inspection.sampling == .yuv420
                && abs(adopted.quality - 0.32) < 1e-6
                && adopted.iterations == 5
                && adopted.retryQuality == retryQualities.first
                && adopted.retryBytes == retry420.count
                && adopted.warning?.contains("4:2:2") == true
                && adopted.warning?.contains("4:2:0") == true,
              "adopted retry preserves original and new quality/size reports")

        retryCalls = 0
        let budgetRejected = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
            initialData: retry422,
            initialQuality: 0.40,
            initialIterations: 4,
            expectedWidth: 345,
            expectedHeight: 255,
            maximumBytes: retry420.count - 1,
            encoder: { _ in
                retryCalls += 1
                return retry420
            })
        check(retryCalls == 1 && budgetRejected.retried && !budgetRejected.adoptedRetry
                && budgetRejected.jpegData == retry422
                && budgetRejected.quality == 0.40
                && budgetRejected.iterations == 5
                && budgetRejected.inspection.sampling == .yuv422
                && !budgetRejected.inspection.isCompatible
                && budgetRejected.warning?.contains("上限") == true
                && budgetRejected.warning?.contains("32%") == true,
              "retry over byte budget is rejected, keeping original quality and size")

        retryCalls = 0
        let stillNon420 = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
            initialData: retry422,
            initialQuality: 0.40,
            initialIterations: 4,
            expectedWidth: 345,
            expectedHeight: 255,
            maximumBytes: 9000,
            encoder: { _ in
                retryCalls += 1
                return retry422
            })
        check(retryCalls == 1 && stillNon420.retried && !stillNon420.adoptedRetry
                && stillNon420.jpegData == retry422
                && stillNon420.quality == 0.40
                && !stillNon420.inspection.isCompatible
                && stillNon420.warning?.contains("保留原文件") == true,
              "retry that remains non-4:2:0 is rejected with a warning")

        retryCalls = 0
        let wrongSizeRetry = Self.makeSyntheticJPEG(width: 320, height: 240)
        let dimsRejected = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
            initialData: retry422,
            initialQuality: 0.40,
            initialIterations: 4,
            expectedWidth: 345,
            expectedHeight: 255,
            maximumBytes: 9000,
            encoder: { _ in
                retryCalls += 1
                return wrongSizeRetry
            })
        check(retryCalls == 1 && dimsRejected.retried && !dimsRejected.adoptedRetry
                && dimsRejected.jpegData == retry422
                && dimsRejected.warning != nil,
              "retry with mismatched dimensions is not adopted")

        retryCalls = 0
        let noRetry = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
            initialData: retry420,
            initialQuality: 0.40,
            initialIterations: 2,
            expectedWidth: 345,
            expectedHeight: 255,
            maximumBytes: 9000,
            encoder: { _ in
                retryCalls += 1
                return retry422
            })
        check(retryCalls == 0 && !noRetry.retried && !noRetry.adoptedRetry
                && noRetry.jpegData == retry420
                && noRetry.quality == 0.40 && noRetry.iterations == 2
                && noRetry.warning == nil && noRetry.inspection.isCompatible,
              "valid 4:2:0 makes no retry")

        retryCalls = 0
        let invalidNoRetry = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
            initialData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            initialQuality: 0.40,
            initialIterations: 1,
            expectedWidth: 345,
            expectedHeight: 255,
            maximumBytes: 9000,
            encoder: { _ in
                retryCalls += 1
                return retry420
            })
        check(retryCalls == 0 && !invalidNoRetry.retried
                && !invalidNoRetry.inspection.isCompatible,
              "invalid header is not retried")

        let custom422 = Self.makeSyntheticJPEG(width: 400, height: 300,
                                               components: comps422)
        retryCalls = 0
        let customRetry = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
            initialData: custom422,
            initialQuality: 0.40,
            initialIterations: 2,
            expectedWidth: 400,
            expectedHeight: 300,
            maximumBytes: 9000,
            encoder: { _ in
                retryCalls += 1
                return retry420
            })
        check(retryCalls == 0 && !customRetry.retried && !customRetry.adoptedRetry
                && customRetry.jpegData == custom422
                && customRetry.quality == 0.40
                && customRetry.inspection.isCompatible
                && customRetry.inspection.isAdvisoryOnly
                && customRetry.warning == nil,
              "custom resolution skips 345x255 retry and stays usable with advisory only")

        // MARK: Injected mock integration (image + wheel, no vehicle)

        let integrationPeer = MockPeer(mtu: 247, protocolVersion: 21)
        let integration = NiuBLEAuthorizedIntegration(
            wheelRouter: NiuWheelRouter(settings: NiuWheelSettings(enabled: true)),
            transportProvider: { integrationPeer }
        )
        let filePolicy = NiuBLEFileChecksumPolicy(versionTableV3: true, versionTableV4: false)
        let checkData = Data("123456789".utf8)
        let fileChecks = NiuBLEFileChecksumPolicy.diagnostics(checkData)
        check(fileChecks.sum16 == 477 && fileChecks.crc16Modbus == 0x4B37 &&
              fileChecks.reflectedCRC32 == 0x2DFD2D88, "whole file checksums")
        check(NiuBLEFileChecksumPolicy(versionTableV3: nil, versionTableV4: true) == nil,
              "unknown target cannot authorize a checksum policy")
        for v3 in [false, true] {
            for v4 in [false, true] {
                let policy = NiuBLEFileChecksumPolicy(versionTableV3: v3, versionTableV4: v4)
                let expected: UInt32 = v4 ? 0x2DFD2D88 : (v3 ? 477 : 0x4B37)
                check(policy.target == (v3 ? 0x12 : 0x25) &&
                      policy.value(for: checkData, protocolVersion: 21) == expected &&
                      policy.value(for: checkData, protocolVersion: 20) == (expected & 0xffff),
                      "target and checksum selected independently")
            }
        }
        var invalidGroupProfile = NiuAdaptiveNavigationImageProfile()
        invalidGroupProfile.chunkGroupSize = 31
        check(!invalidGroupProfile.isValid,
              "saved adaptive profile rejects groups above the 30-chunk protocol limit")
        check(imageProfile.usableBytes(mtuSize: 247, protocolVersion: 21, gattWriteLimit: 100) == 85,
              "actual write limit clamps v21 payload")
        check(integration.imageReadiness(imageProfile) == .missingFileChecksumCapability,
              "require an explicit file policy")
        check(integration.imageReadiness(imageProfile, fileChecksumPolicy: filePolicy) == .ready(usableBytes: 227),
              "mock integration readiness uses the task MTU")
        integration.setBusinessSessionBound(true)
        check(integration.handleDecodedWheelCommand(source: .dbPngV3, appCommand: 2)
                == .rotated(direction: .next, source: .vehicle),
              "mock integration routes a decoded wheel command")
        integration.setBusinessSessionBound(false)
        check(integration.handleDecodedWheelCommand(source: .dbPngV3, appCommand: 2)
                == .noBusinessSession,
              "mock integration gates the wheel on the business session")

        let preparedJPEG = Data([0xFF, 0xD8]) + Data(repeating: 0x22, count: 5000) + Data([0xFF, 0xD9])
        let preparedImage = NiuBLEPreparedNavigationImage(jpegData: preparedJPEG,
                                                          width: 345,
                                                          height: 255)
        check(preparedImage.isValid, "prepared image validates SOI/EOI and bounds")
        check(preparedImage.isValid && !preparedImage.inspection.isHeaderValid
                && !preparedImage.inspection.isCompatible,
              "synthetic arbitrary bytes keep legacy isValid but fail preflight")
        try! integration.sendImage(preparedImage,
                                   profile: imageProfile,
                                   acknowledgementTimeout: 1,
                                   fileChecksumPolicy: filePolicy,
                                   now: 0)
        var integrationNow: TimeInterval = 1
        var integrationSteps = 0
        while integration.isTransferActive, integrationSteps < 200 {
            if let ack = integrationPeer.acknowledgements.first {
                integrationPeer.acknowledgements.removeFirst()
                try! integration.receive(ack, now: integrationNow)
            } else {
                integrationNow += 1
                _ = integration.tick(now: integrationNow)
            }
            integrationSteps += 1
        }
        check(integration.lastResult?.completed == true,
              "mock integration completes the image transfer")
        check(integration.lastResult?.payloadBudget == 227,
              "mock integration uses the 227-byte payload")
        check(integration.lastResult?.chunkCount == 23,
              "mock integration reports 23 chunks")
        check(integrationPeer.protocolViolation == nil,
              "mock integration keeps the sender contract")
        let completedResult = integration.lastResult
        do {
            try integration.receive(NiuBLEProjectionAcknowledgement(
                sessionToken: integrationPeer.sessionToken,
                confirmedThroughIndex: 0), now: 50)
            check(false, "late ACK after completion must not be accepted")
        } catch let error as NiuBLEIntegrationError {
            check(error == .noActiveTransfer, "late ACK reports no active transfer")
        } catch {
            check(false, "late ACK returned unexpected error")
        }
        check(integration.lastResult == completedResult && !integration.isTransferActive,
              "late ACK cannot mutate a completed transfer result")

        // A full-group timeout resend is a retransmit too, not only selective
        // missing-index replies; the trace counter must include those chunks.
        let timeoutRetransmitPeer = MockPeer(mtu: 247, protocolVersion: 21)
        let timeoutIntegration = NiuBLEAuthorizedIntegration(transportProvider: { timeoutRetransmitPeer })
        try! timeoutIntegration.sendImage(preparedImage, profile: imageProfile,
                                          acknowledgementTimeout: 1,
                                          fileChecksumPolicy: filePolicy, now: 0)
        _ = timeoutIntegration.tick(now: 1.1)
        check(timeoutIntegration.isTransferActive &&
              NiuBLEProjectionRetransmitCounter.chunkCount(in: timeoutIntegration.trace) == 23,
              "timeout group resend counts all resent chunks in retransmit statistics")
        timeoutIntegration.stop()

        let staleAckPeer = MockPeer(mtu: 247, protocolVersion: 21)
        let staleIntegration = NiuBLEAuthorizedIntegration(transportProvider: { staleAckPeer })
        try! staleIntegration.sendImage(preparedImage, profile: imageProfile, fileChecksumPolicy: filePolicy, now: 0)
        do {
            try staleIntegration.receive(NiuBLEProjectionAcknowledgement(
                sessionToken: staleAckPeer.sessionToken &+ 1,
                confirmedThroughIndex: 0), now: 1)
            check(false, "mock integration rejects a stale session acknowledgement")
        } catch let error as NiuBLEIntegrationError {
            check(error == .rejectedAcknowledgement,
                  "mock integration rejects a stale session acknowledgement")
        } catch {
            check(false, "integration stale ack unexpected error")
        }
        staleIntegration.stop()
        check(staleIntegration.lastResult?.cancelled == true, "mock integration stop cancels")
        check(!staleIntegration.isTransferActive, "mock integration stop clears the active transfer")

        let noProviderIntegration = NiuBLEAuthorizedIntegration()
        check(noProviderIntegration.imageReadiness(imageProfile) == .noAuthorizedSession,
              "mock integration reports the missing authorized session")
        do {
            try noProviderIntegration.sendImage(preparedImage, profile: imageProfile, now: 0)
            check(false, "mock integration refuses an image without a session")
        } catch let error as NiuBLEIntegrationError {
            check(error == .notReady(.noAuthorizedSession),
                  "mock integration refuses an image without a session")
        } catch {
            check(false, "integration no-session unexpected error")
        }

        let strictPeer = MockPeer(mtu: 247, protocolVersion: 21)
        let strictIntegration = NiuBLEAuthorizedIntegration(transportProvider: { strictPeer })
        do {
            try strictIntegration.sendImage(preparedImage,
                                            profile: imageProfile,
                                            requireCompatibleHeader: true,
                                            now: 0)
            check(false, "strict gate rejects malformed header")
        } catch let error as NiuBLEIntegrationError {
            check(error == .invalidImage && !strictIntegration.isTransferActive
                    && strictPeer.messages.isEmpty,
                  "strict real-send gate rejects malformed header before any write")
        } catch {
            check(false, "strict gate unexpected error")
        }
        let strictValidPeer = MockPeer(mtu: 247, protocolVersion: 21)
        let strictValidIntegration = NiuBLEAuthorizedIntegration(
            transportProvider: { strictValidPeer })
        let strictValidImage = NiuBLEPreparedNavigationImage(
            jpegData: Self.makeSyntheticJPEG(width: 345, height: 255),
            width: 345, height: 255)
        do {
            try strictValidIntegration.sendImage(strictValidImage,
                                                 profile: imageProfile,
                                                 requireCompatibleHeader: true,
                                                 fileChecksumPolicy: filePolicy,
                                                 now: 0)
            check(strictValidIntegration.isTransferActive,
                  "strict real-send gate accepts compatible baseline 4:2:0 header")
            strictValidIntegration.stop()
        } catch {
            check(false, "strict valid gate unexpected error \(error)")
        }

        // MARK: Navigation field assembly (families, 2/6 fields, unicode)

        let navigationStep = NiuNavigationStep(maneuverCode: 2,
                                               remainingMetres: 300,
                                               tripProgressPercent: 42,
                                               remainingDecametres: 1250,
                                               etaHour: 14,
                                               etaMinute: 5,
                                               nextRoad: "人民大道")
        let compactV3 = try! NiuNavigationAssembler.assemble(step: navigationStep,
                                                             family: .dbPngV3,
                                                             capability: .compact)
        check(compactV3.fields.count == 2,
              "compact navigation sends exactly two fields")
        check(compactV3.fields["db_navigation_text_turn_information"] == "2"
                && compactV3.fields["db_navigation_distance"] == "300",
              "compact V3 field keys and values")
        check(compactV3.fields["db_navigation_name"] == nil,
              "compact navigation omits the road name")

        let fullK = try! NiuNavigationAssembler.assemble(step: navigationStep,
                                                         family: .dbKPngV3,
                                                         capability: .full)
        check(fullK.fields.count == 6, "full navigation sends six fields")
        check(fullK.fields["db_k_navigation_text_turn_information"] == "2",
              "K turn field carries the maneuver code")
        check(fullK.fields["db_k_navigation_distance"] == "300",
              "K distance field carries the step metres")
        check(fullK.fields["db_navigation_rate"] == "42", "K keeps the V3 rate key")
        check(fullK.fields["db_k_navigation_remain_mileage"] == "1250",
              "K remaining field carries the trip decametres")
        check(fullK.fields["db_k_navigation_remain_min"] == String(14 << 8 | 5),
              "ETA packs hour<<8|minute")
        check(fullK.fields["db_navigation_name"] == "人民大道", "K keeps the V3 name key")

        let fullV4 = try! NiuNavigationAssembler.assemble(step: navigationStep,
                                                          family: .ecuPngV4,
                                                          capability: .full)
        check(fullV4.fields["ecu_db_navigation_text_turn_information"] == "2",
              "V4 turn field uses the navigation prefix")
        check(fullV4.fields["ecu_db_navigation_distance"] == "300",
              "V4 distance field uses the navigation prefix")
        check(fullV4.fields["ecu_db_navigation_rate"] == "42",
              "V4 rate field uses the navigation prefix")
        check(fullV4.fields["ecu_db_navigation_remain_mileage"] == "1250",
              "V4 remaining field uses the navigation prefix")
        check(fullV4.fields["ecu_db_navigation_remain_min"] == String(14 << 8 | 5),
              "V4 ETA field packs hour<<8|minute")
        check(fullV4.fields["db_navigation_name"] == "人民大道", "V4 keeps the unprefixed name key")

        let longRoad = String(repeating: "路", count: 20)
        let truncatedRoad = NiuNavigationAssembler.truncatedRoad(longRoad)
        check(truncatedRoad.utf8.count == 30 && truncatedRoad.utf8.count <= 32,
              "unicode road truncation stays within 32 bytes without splitting")
        check(longRoad.hasPrefix(truncatedRoad), "unicode truncation keeps a prefix")
        let longASCII = String(repeating: "a", count: 40)
        check(NiuNavigationAssembler.truncatedRoad(longASCII).utf8.count == 32,
              "ASCII road truncation uses the full 32 bytes")
        let truncatedAssembly = try! NiuNavigationAssembler.assemble(
            step: NiuNavigationStep(maneuverCode: 3, remainingMetres: 10, nextRoad: longRoad),
            family: .dbPngV3,
            capability: .full)
        check(truncatedAssembly.roadWasTruncated,
              "assembly reports a truncated road")
        check(truncatedAssembly.fields["db_navigation_name"]?.utf8.count == 30,
              "assembly writes the truncated road")

        let slightLeftAssembly = try! NiuNavigationAssembler.assemble(
            step: NiuNavigationStep(maneuverCode: 4, remainingMetres: 10),
            family: .dbPngV3, capability: .compact)
        check(slightLeftAssembly.fields["db_navigation_text_turn_information"] == "4",
              "navigation accepts full official turn codes such as 4")
        expectNavigationError("navigation rejects maneuver 9", .invalidManeuver(9)) {
            _ = try NiuNavigationAssembler.assemble(
                step: NiuNavigationStep(maneuverCode: 9, remainingMetres: 10),
                family: .dbPngV3, capability: .compact)
        }
        expectNavigationError("navigation rejects negative distance", .invalidDistance(-1)) {
            _ = try NiuNavigationAssembler.assemble(
                step: NiuNavigationStep(maneuverCode: 1, remainingMetres: -1),
                family: .dbPngV3, capability: .compact)
        }
        expectNavigationError("navigation rejects progress 101", .invalidProgress(101)) {
            _ = try NiuNavigationAssembler.assemble(
                step: NiuNavigationStep(maneuverCode: 1, remainingMetres: 10, tripProgressPercent: 101),
                family: .dbPngV3, capability: .full)
        }
        expectNavigationError("navigation rejects negative remaining", .invalidRemaining(-1)) {
            _ = try NiuNavigationAssembler.assemble(
                step: NiuNavigationStep(maneuverCode: 1, remainingMetres: 10, remainingDecametres: -1),
                family: .dbPngV3, capability: .full)
        }
        expectNavigationError("navigation rejects ETA 24:00", .invalidETA(hour: 24, minute: 0)) {
            _ = try NiuNavigationAssembler.assemble(
                step: NiuNavigationStep(maneuverCode: 1, remainingMetres: 10, etaHour: 24),
                family: .dbPngV3, capability: .full)
        }
        expectNavigationError("navigation rejects ETA minute 60", .invalidETA(hour: 1, minute: 60)) {
            _ = try NiuNavigationAssembler.assemble(
                step: NiuNavigationStep(maneuverCode: 1, remainingMetres: 10, etaHour: 1, etaMinute: 60),
                family: .dbPngV3, capability: .full)
        }

        // Vehicle authorization lifecycle: offline-first state engine and its simulator.
        let authorizationPolicy = NiuVehicleAuthorizationPolicy(maximumAttempts: 3,
                                                                responseTimeout: 5,
                                                                initialBackoff: 1,
                                                                maximumBackoff: 4)
        check(NiuVehicleAuthorizationPolicy(maximumAttempts: 9).maximumAttempts == 3,
              "authorization policy caps total attempts at three")

        func authorizationResponse(_ identity: NiuVehicleAuthorizationIdentity,
                                   _ reply: NiuVehicleAuthorizationReply)
            -> NiuVehicleAuthorizationResponse {
            NiuVehicleAuthorizationResponse(identity: identity, reply: reply)
        }

        func makeAuthorizationEngine(_ provider: MockAuthorizationProvider,
                                     mode: NiuVehicleAuthorizationEngine.Mode = .liveAuthorizedAdapter)
            -> NiuVehicleAuthorizationEngine {
            NiuVehicleAuthorizationEngine(mode: mode,
                                          provider: provider,
                                          policy: authorizationPolicy,
                                          timeSource: { provider.callbackTime })
        }

        let missingAuthorizationProvider = NiuVehicleAuthorizationEngine(mode: .liveAuthorizedAdapter,
                                                                         provider: nil,
                                                                         policy: authorizationPolicy)
        check(!missingAuthorizationProvider.begin(generation: 1, now: 0),
              "authorization without provider does not start")
        check(missingAuthorizationProvider.phase == .unavailable,
              "authorization without provider stays unavailable")
        check(missingAuthorizationProvider.attemptCount == 0,
              "authorization without provider sends no attempt")
        let missingOfflineEngine = NiuVehicleAuthorizationEngine(mode: .offlineSimulation,
                                                                 provider: nil,
                                                                 policy: authorizationPolicy)
        check(!missingOfflineEngine.begin(generation: 1, now: 0),
              "offline authorization still needs an explicit provider")
        check(missingOfflineEngine.phase == .unavailable,
              "offline authorization without provider is unavailable")

        let nonLiveProvider = MockAuthorizationProvider(isLiveAuthorizedAdapter: false,
                                                        authorizedConnectionGeneration: 1)
        let nonLiveEngine = makeAuthorizationEngine(nonLiveProvider)
        check(!nonLiveEngine.begin(generation: 1, now: 0),
              "authorization rejects a provider that is not live")
        check(nonLiveProvider.requests.isEmpty,
              "non-live provider receives no request")

        let mismatchedProvider = MockAuthorizationProvider(isLiveAuthorizedAdapter: true,
                                                           authorizedConnectionGeneration: 2)
        let mismatchedEngine = makeAuthorizationEngine(mismatchedProvider)
        check(!mismatchedEngine.begin(generation: 1, now: 0),
              "authorization rejects a mismatched connection generation")
        check(mismatchedEngine.phase == .unavailable,
              "mismatched adapter is unavailable")

        let successProvider = MockAuthorizationProvider(isLiveAuthorizedAdapter: true,
                                                        authorizedConnectionGeneration: 1)
        let successEngine = makeAuthorizationEngine(successProvider)
        check(successEngine.begin(generation: 1, now: 0),
              "authorization starts with a live matching adapter")
        check(successProvider.requests.count == 1,
              "authorization asks the provider once")
        guard let successRequest = successProvider.lastRequest else {
            fatalError("authorization provider did not receive a request")
        }
        check(successRequest.identity.attempt == 1,
              "authorization first attempt is 1")
        check(successRequest.identity.connectionGeneration == 1,
              "authorization request is bound to the connection generation")
        check(successRequest.origin == .liveAuthorizedAdapter,
              "live request is typed as a live adapter request")
        successProvider.respond(to: successRequest.identity, reply: .granted)
        check(successEngine.phase == .completed(.liveAdapterAccepted(attempts: 1)),
              "authorization completes after a live grant")
        check(successEngine.outcome == .liveAdapterAccepted(attempts: 1),
              "live grant is never typed as a simulation")
        successProvider.respond(to: successRequest.identity, reply: .granted)
        check(successEngine.phase == .completed(.liveAdapterAccepted(attempts: 1)),
              "duplicate authorization reply does not change the result")
        check(successEngine.trace.contains { $0.reason == .duplicateResponse },
              "duplicate rejection is traced")
        check(!successEngine.reconnect(generation: 2, now: 2),
              "reconnect requires a prior disconnect")

        let rejectionProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let rejectionEngine = makeAuthorizationEngine(rejectionProvider)
        rejectionEngine.begin(generation: 1, now: 0)
        guard let rejectionRequest = rejectionProvider.lastRequest else {
            fatalError("rejection provider did not receive a request")
        }
        rejectionProvider.respond(to: rejectionRequest.identity, reply: .denied)
        check(rejectionEngine.phase == .denied(attempt: 1),
              "denial is terminal on the first attempt")
        check(rejectionEngine.outcome == nil,
              "denial produces no authorization outcome")
        rejectionEngine.tick(now: 100)
        check(rejectionEngine.phase == .denied(attempt: 1),
              "denial never retries")
        check(rejectionEngine.trace.last?.state == .denied &&
              rejectionEngine.trace.last?.reason == .responseDenied,
              "a genuine rejected reply records the vehicle rejection reason")

        let localAuthorizationFailures: [NiuVehicleAuthorizationLocalFailure] = [
            .savedCredentialUnavailable, .credentialMismatch, .peerMismatch, .bindingSaveFailed
        ]
        for failure in localAuthorizationFailures {
            let localProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
            let localEngine = makeAuthorizationEngine(localProvider)
            localEngine.begin(generation: 1, now: 0)
            guard let localRequest = localProvider.lastRequest else {
                fatalError("local authorization failure provider did not receive a request")
            }
            localProvider.respond(to: localRequest.identity, reply: .deniedLocally(failure))
            check(localEngine.phase == .denied(attempt: 1),
                  "local failure \(failure) reaches the same denied terminal state")
            check(localEngine.attemptCount == 1 && localEngine.outcome == nil,
                  "local failure \(failure) uses one attempt and produces no grant")
            check(localEngine.trace.last?.state == .denied &&
                  localEngine.trace.last?.reason == failure.logReason,
                  "local failure \(failure) records its exact fixed log reason")
            check(!localEngine.trace.contains { $0.reason == .responseDenied },
                  "local failure \(failure) does not log vehicle rejection")
            localEngine.tick(now: 100)
            check(localEngine.phase == .denied(attempt: 1) &&
                  localProvider.requests.count == 1,
                  "local failure \(failure) never retries")
        }
        check(NiuVehicleAuthorizationLogReason.responseDenied.rawValue == 4 &&
              NiuVehicleAuthorizationLogReason.savedCredentialUnavailable.rawValue == 15 &&
              NiuVehicleAuthorizationLogReason.credentialMismatch.rawValue == 16 &&
              NiuVehicleAuthorizationLogReason.peerMismatch.rawValue == 17 &&
              NiuVehicleAuthorizationLogReason.bindingSaveFailed.rawValue == 18,
              "authorization log reasons keep existing raw values and add local failures")

        let retryProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let retryEngine = makeAuthorizationEngine(retryProvider)
        retryEngine.begin(generation: 1, now: 0)
        retryProvider.respondToLast(.transientFailure)
        check(retryEngine.phase == .waitingToRetry(nextAttempt: 2),
              "transient failure schedules a retry")
        retryEngine.tick(now: 0.5)
        check(retryEngine.attemptCount == 1,
              "backoff waits before the first retry")
        retryEngine.tick(now: 1)
        check(retryEngine.attemptCount == 2,
              "first retry dispatches after the initial backoff")
        retryProvider.respondToLast(.transientFailure)
        check(retryEngine.phase == .waitingToRetry(nextAttempt: 3),
              "second transient failure schedules the final attempt")
        retryEngine.tick(now: 2.5)
        check(retryEngine.attemptCount == 2,
              "exponential backoff waits longer before the final attempt")
        retryEngine.tick(now: 3)
        check(retryEngine.attemptCount == 3,
              "final retry dispatches after the exponential backoff")
        retryProvider.respondToLast(.granted)
        check(retryEngine.outcome == .liveAdapterAccepted(attempts: 3),
              "authorization succeeds on the final bounded attempt")

        let exhaustionProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let exhaustionEngine = makeAuthorizationEngine(exhaustionProvider)
        exhaustionEngine.begin(generation: 1, now: 0)
        exhaustionProvider.respondToLast(.transientFailure)
        exhaustionEngine.tick(now: 1)
        exhaustionProvider.respondToLast(.transientFailure)
        exhaustionEngine.tick(now: 3)
        exhaustionProvider.respondToLast(.transientFailure)
        check(exhaustionEngine.phase == .exhausted(attempts: 3),
              "transient failures exhaust after three total attempts")
        let exhaustedRequests = exhaustionProvider.requests.count
        exhaustionEngine.tick(now: 100)
        check(exhaustionProvider.requests.count == exhaustedRequests,
              "exhaustion never schedules another attempt")

        let timeoutProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let timeoutEngine = makeAuthorizationEngine(timeoutProvider)
        timeoutEngine.begin(generation: 1, now: 0)
        guard let timeoutRequest = timeoutProvider.lastRequest else {
            fatalError("timeout provider did not receive a request")
        }
        timeoutEngine.tick(now: 4.999)
        check(timeoutEngine.phase == .requesting(attempt: 1),
              "authorization waits for the full timeout")
        timeoutEngine.tick(now: 5)
        check(timeoutEngine.phase == .waitingToRetry(nextAttempt: 2),
              "timeout schedules the next attempt")
        timeoutProvider.callbackTime = 5.1
        timeoutProvider.respond(to: timeoutRequest.identity, reply: .granted)
        check(timeoutEngine.phase == .waitingToRetry(nextAttempt: 2),
              "late reply after timeout is discarded")
        check(timeoutEngine.trace.contains { $0.reason == .staleResponse },
              "late reply after timeout is traced")
        timeoutEngine.tick(now: 6)
        check(timeoutEngine.phase == .requesting(attempt: 2),
              "timeout retry starts a fresh attempt")
        timeoutEngine.cancel(now: 6.1)

        let deadlineProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let deadlineEngine = makeAuthorizationEngine(deadlineProvider)
        deadlineEngine.begin(generation: 1, now: 0)
        guard let deadlineRequest = deadlineProvider.lastRequest else {
            fatalError("deadline provider did not receive a request")
        }
        deadlineProvider.callbackTime = authorizationPolicy.responseTimeout
        deadlineProvider.respond(to: deadlineRequest.identity, reply: .granted)
        check(deadlineEngine.phase == .waitingToRetry(nextAttempt: 2),
              "reply exactly at the deadline expires without a tick")
        check(deadlineEngine.outcome == nil,
              "deadline reply never grants authorization")
        check(deadlineEngine.trace.contains { $0.reason == .attemptTimedOut },
              "deadline reply is traced as a timeout")
        check(deadlineProvider.cancellations == [deadlineRequest.identity],
              "deadline reply cancels the expired provider attempt")

        let revokedProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let revokedEngine = makeAuthorizationEngine(revokedProvider)
        revokedEngine.begin(generation: 1, now: 0)
        guard let revokedRequest = revokedProvider.lastRequest else {
            fatalError("revoked provider did not receive a request")
        }
        revokedProvider.isLiveAuthorizedAdapter = false
        revokedProvider.respond(to: revokedRequest.identity, reply: .granted)
        check(revokedEngine.phase == .unavailable,
              "revoked provider reply cannot grant authorization")
        check(revokedEngine.outcome == nil,
              "revoked provider reply has no outcome")
        check(revokedEngine.trace.contains { $0.reason == .providerUnavailable },
              "revoked provider reply is traced as unavailable")

        let changedGenerationProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let changedGenerationEngine = makeAuthorizationEngine(changedGenerationProvider)
        changedGenerationEngine.begin(generation: 1, now: 0)
        guard let changedGenerationRequest = changedGenerationProvider.lastRequest else {
            fatalError("changed-generation provider did not receive a request")
        }
        changedGenerationProvider.authorizedConnectionGeneration = 2
        changedGenerationProvider.respond(to: changedGenerationRequest.identity, reply: .granted)
        check(changedGenerationEngine.phase == .unavailable,
              "provider generation change invalidates an in-flight reply")
        check(changedGenerationEngine.outcome == nil,
              "generation-mismatched reply has no outcome")

        let connectedReconnectProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let connectedReconnectEngine = makeAuthorizationEngine(connectedReconnectProvider)
        connectedReconnectEngine.begin(generation: 1, now: 0)
        check(!connectedReconnectEngine.reconnect(generation: 5, now: 0.5),
              "reconnect is refused while still connected")
        check(connectedReconnectProvider.requests.count == 1,
              "refused reconnect submits no request")
        check(connectedReconnectEngine.phase == .requesting(attempt: 1),
              "refused reconnect leaves the attempt pending")

        let cancellationProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let cancellationEngine = makeAuthorizationEngine(cancellationProvider)
        cancellationEngine.begin(generation: 1, now: 0)
        guard let cancellationRequest = cancellationProvider.lastRequest else {
            fatalError("cancellation provider did not receive a request")
        }
        cancellationEngine.cancel(now: 1)
        check(cancellationEngine.phase == .cancelled,
              "authorization can be cancelled")
        check(cancellationProvider.cancellations == [cancellationRequest.identity],
              "cancellation reaches the provider")
        cancellationProvider.callbackTime = 2
        cancellationProvider.respond(to: cancellationRequest.identity, reply: .granted)
        check(cancellationEngine.phase == .cancelled,
              "reply after cancellation is discarded")
        check(cancellationEngine.trace.contains { $0.reason == .staleResponse },
              "reply after cancellation is traced")
        check(cancellationEngine.outcome == nil,
              "cancellation clears the outcome")

        let synchronousCancelProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let synchronousCancelEngine = makeAuthorizationEngine(synchronousCancelProvider)
        synchronousCancelEngine.begin(generation: 1, now: 0)
        guard let synchronousCancelRequest = synchronousCancelProvider.lastRequest else {
            fatalError("synchronous cancel provider did not receive a request")
        }
        synchronousCancelProvider.cancelReply = .granted
        synchronousCancelEngine.cancel(now: 1)
        check(synchronousCancelEngine.phase == .cancelled,
              "synchronous cancel callback cannot complete the flow")
        check(synchronousCancelEngine.outcome == nil,
              "synchronous cancel callback has no outcome")
        check(synchronousCancelEngine.trace.contains { $0.reason == .staleResponse },
              "synchronous cancel callback is traced as stale")
        check(synchronousCancelProvider.cancellations == [synchronousCancelRequest.identity],
              "synchronous cancel reaches the provider")

        let synchronousDisconnectProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let synchronousDisconnectEngine = makeAuthorizationEngine(synchronousDisconnectProvider)
        synchronousDisconnectEngine.begin(generation: 1, now: 0)
        guard let synchronousDisconnectRequest = synchronousDisconnectProvider.lastRequest else {
            fatalError("synchronous disconnect provider did not receive a request")
        }
        synchronousDisconnectProvider.cancelReply = .granted
        synchronousDisconnectEngine.disconnect(now: 1)
        check(synchronousDisconnectEngine.phase == .disconnected,
              "synchronous disconnect callback cannot complete the flow")
        check(synchronousDisconnectEngine.outcome == nil,
              "synchronous disconnect callback has no outcome")
        check(synchronousDisconnectEngine.trace.contains { $0.reason == .staleResponse },
              "synchronous disconnect callback is traced as stale")
        check(synchronousDisconnectProvider.cancellations == [synchronousDisconnectRequest.identity],
              "synchronous disconnect reaches the provider")

        let identityProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let identityEngine = makeAuthorizationEngine(identityProvider)
        identityEngine.begin(generation: 1, now: 0)
        guard let identityRequest = identityProvider.lastRequest else {
            fatalError("identity provider did not receive a request")
        }
        let wrongRun = NiuVehicleAuthorizationIdentity(
            runID: identityRequest.identity.runID + 1,
            attempt: identityRequest.identity.attempt,
            connectionGeneration: identityRequest.identity.connectionGeneration)
        let wrongAttempt = NiuVehicleAuthorizationIdentity(
            runID: identityRequest.identity.runID,
            attempt: identityRequest.identity.attempt + 1,
            connectionGeneration: identityRequest.identity.connectionGeneration)
        let wrongGeneration = NiuVehicleAuthorizationIdentity(
            runID: identityRequest.identity.runID,
            attempt: identityRequest.identity.attempt,
            connectionGeneration: identityRequest.identity.connectionGeneration + 1)
        identityProvider.respondRaw(authorizationResponse(wrongRun, .granted))
        identityProvider.respondRaw(authorizationResponse(wrongAttempt, .granted))
        identityProvider.respondRaw(authorizationResponse(wrongGeneration, .granted))
        check(identityEngine.phase == .requesting(attempt: 1),
              "wrong identities do not disturb the pending request")
        check(identityEngine.trace.filter { $0.reason == .staleResponse }.count == 3,
              "wrong run, attempt and generation identities are all traced as stale")
        identityProvider.respond(to: identityRequest.identity, reply: .granted)
        check(identityEngine.outcome == .liveAdapterAccepted(attempts: 1),
              "correct identity still completes after wrong replies")

        let invalidateProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let invalidateEngine = makeAuthorizationEngine(invalidateProvider)
        invalidateEngine.begin(generation: 1, now: 0)
        invalidateProvider.respondToLast(.granted)
        check(invalidateEngine.outcome != nil,
              "authorization result exists before disconnect")
        invalidateEngine.disconnect(now: 1)
        check(invalidateEngine.phase == .disconnected,
              "disconnect moves authorization to disconnected")
        check(invalidateEngine.outcome == nil,
              "disconnect invalidates the prior authorization result")
        check(invalidateEngine.reconnect(generation: 2, now: 2),
              "reconnect accepts a fresh generation")
        check(invalidateEngine.phase == .idle,
              "reconnect without an active flow does not restart")
        check(invalidateProvider.requests.count == 1,
              "reconnect without an active flow sends no request")

        let reconnectProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let reconnectEngine = makeAuthorizationEngine(reconnectProvider)
        reconnectEngine.begin(generation: 1, now: 0)
        guard let staleRequest = reconnectProvider.lastRequest else {
            fatalError("reconnect provider did not receive the first request")
        }
        reconnectEngine.disconnect(now: 1)
        check(reconnectProvider.cancellations == [staleRequest.identity],
              "disconnect cancels the pending request")
        reconnectProvider.authorizedConnectionGeneration = 2
        reconnectEngine.reconnect(generation: 2, now: 2)
        check(reconnectProvider.requests.count == 2,
              "reconnect starts a fresh request for the active flow")
        guard let freshRequest = reconnectProvider.lastRequest else {
            fatalError("reconnect provider did not receive the fresh request")
        }
        check(freshRequest.identity.runID != staleRequest.identity.runID,
              "reconnect uses a fresh run identity")
        check(freshRequest.identity.connectionGeneration == 2,
              "reconnect request binds the fresh generation")
        check(freshRequest.identity.attempt == 1,
              "reconnect restarts at attempt 1")
        reconnectProvider.respond(to: staleRequest.identity, reply: .granted)
        reconnectProvider.respond(to: staleRequest.identity, reply: .granted)
        check(reconnectEngine.phase == .requesting(attempt: 1),
              "stale generation replies leave the fresh request pending")
        check(reconnectEngine.trace.filter { $0.reason == .staleResponse }.count == 2,
              "stale generation replies are discarded")
        reconnectProvider.respond(to: freshRequest.identity, reply: .granted)
        check(reconnectEngine.outcome == .liveAdapterAccepted(attempts: 1),
              "fresh generation reply completes the flow")
        check(!reconnectEngine.reconnect(generation: 2, now: 3),
              "reconnect rejects a non-newer generation")

        let simulationSuccess = NiuVehicleAuthorizationSimulation.run(.success)
        check(simulationSuccess.phase == .completed(.offlineSimulationSucceeded(attempts: 1)),
              "simulated success is typed as offline")
        check(simulationSuccess.succeededOffline,
              "simulated success reports offline success")
        check(simulationSuccess.trace.allSatisfy { $0.offline },
              "simulator trace is entirely offline")

        let simulationRejection = NiuVehicleAuthorizationSimulation.run(.rejection)
        check(simulationRejection.phase == .denied(attempt: 1),
              "simulated rejection terminates")
        check(simulationRejection.outcome == nil,
              "simulated rejection has no outcome")
        check(simulationRejection.trace.last?.reason == .responseDenied,
              "simulated rejection keeps the genuine vehicle rejection reason")

        let simulationRetry = NiuVehicleAuthorizationSimulation.run(.transientThenSuccess)
        check(simulationRetry.outcome == .offlineSimulationSucceeded(attempts: 2),
              "simulated transient failure retries then succeeds offline")
        check(simulationRetry.attempts == 2,
              "simulated retry reports two attempts")

        let simulationTimeout = NiuVehicleAuthorizationSimulation.run(.repeatedTimeout)
        check(simulationTimeout.phase == .exhausted(attempts: 3),
              "simulated repeated timeouts exhaust three attempts")
        check(simulationTimeout.attempts == 3,
              "simulated timeout reports three attempts")
        check(simulationTimeout.trace.filter { $0.reason == .attemptTimedOut }.count == 3,
              "simulated timeout records each timeout")

        let simulationDisconnect = NiuVehicleAuthorizationSimulation.run(.disconnectThenStaleReply)
        check(simulationDisconnect.outcome == .offlineSimulationSucceeded(attempts: 1),
              "simulated reconnect succeeds on the fresh generation")
        check(simulationDisconnect.ignoredResponseCount == 1,
              "simulated disconnect discards the stale reply")
        check(simulationDisconnect.trace.contains { $0.reason == .staleResponse },
              "simulated disconnect traces the stale reply")

        let isolationProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 1)
        let isolationEngine = makeAuthorizationEngine(isolationProvider)
        isolationEngine.begin(generation: 1, now: 0)
        isolationProvider.respondToLast(.granted)
        let isolatedPhase = isolationEngine.phase
        _ = NiuVehicleAuthorizationSimulation.run(.success)
        check(isolationEngine.phase == isolatedPhase,
              "simulator does not mutate a live engine")

        let liveInOfflineProvider = MockAuthorizationProvider(isLiveAuthorizedAdapter: true,
                                                              authorizedConnectionGeneration: 1)
        let liveInOfflineEngine = NiuVehicleAuthorizationEngine(mode: .offlineSimulation,
                                                                provider: liveInOfflineProvider,
                                                                policy: authorizationPolicy)
        check(!liveInOfflineEngine.begin(generation: 1, now: 0),
              "offline mode refuses a live provider")
        check(liveInOfflineEngine.phase == .unavailable,
              "live provider in offline mode is unavailable")
        check(liveInOfflineProvider.requests.isEmpty,
              "offline mode never submits to a live provider")

        let offlineModeProvider = MockAuthorizationProvider(isLiveAuthorizedAdapter: false,
                                                            authorizedConnectionGeneration: nil)
        let offlineModeEngine = makeAuthorizationEngine(offlineModeProvider, mode: .offlineSimulation)
        check(offlineModeEngine.begin(generation: 1, now: 0),
              "offline engine runs its own semantic flow")
        check(offlineModeProvider.lastRequest?.origin == .offlineSimulation,
              "offline request is typed as a simulation")
        offlineModeProvider.respondToLast(.granted)
        check(offlineModeEngine.outcome == .offlineSimulationSucceeded(attempts: 1),
              "offline mode never produces a live outcome")

        var authorizationLog = NiuBLEDiagnosticLog(capacity: 8)
        let authorizationLogEvent = NiuBLEDiagnosticLog.Event.vehicleAuthorization(
            offline: true,
            state: .completed,
            attempt: 2,
            reason: .responseAccepted)
        authorizationLog.record(authorizationLogEvent, at: Date(timeIntervalSince1970: 10))
        check(authorizationLog.entries.last?.event == authorizationLogEvent,
              "vehicle authorization log event is recorded")

        // MARK: Continuous navigation image: capability, sync and stream state

        let rateNotReady = NiuNavigationAuthorizationEvidence(generation: 3,
                                                              navigationSupported: true)
        check(rateNotReady.state(expectedGeneration: 3) == .rateNotReady,
              "continuous gating reports rate not ready")
        check(NiuNavigationAuthorizationEvidence(generation: 3, hasSession: false)
                .state(expectedGeneration: 3) == .noSession,
              "continuous gating reports absent session")
        check(NiuNavigationAuthorizationEvidence(generation: 2)
                .state(expectedGeneration: 3) == .staleGeneration(current: 2, expected: 3),
              "continuous gating rejects stale generation")
        check(NiuNavigationAuthorizationEvidence(generation: 3,
                                                 navigationSupported: true,
                                                 busy: true)
                .state(expectedGeneration: 3) == .busy,
              "continuous gating reports busy")
        check(NiuNavigationAuthorizationEvidence(generation: 3,
                                                 navigationSupported: true,
                                                 navigationAvailable: false)
                .state(expectedGeneration: 3) == .navigationUnavailable,
              "continuous gating reports navigation unavailable")
        check(NiuNavigationAuthorizationEvidence(generation: 3, connected: false)
                .state(expectedGeneration: 3) == .disconnected,
              "continuous gating reports disconnect")
        check(NiuNavigationAuthorizationEvidence(generation: 3,
                                                 navigationSupported: true,
                                                 transportReady: false)
                .state(expectedGeneration: 3) == .transportNotReady,
              "continuous gating reports transport not ready")
        check(NiuNavigationAuthorizationEvidence(generation: 3)
                .state(expectedGeneration: 3) == .unsupported,
              "unknown navigation capability is not ready")
        check(NiuNavigationAuthorizationEvidence(generation: 3,
                                                 navigationSupported: true,
                                                 rateReady: true)
                .state(expectedGeneration: 3) == .ready(generation: 3),
              "complete evidence is ready")

        let noAdapterSync = NiuNavigationSyncCoordinator()
        check(noAdapterSync.start(now: 0) == .unavailable(.noSession),
              "sync without an adapter is clearly unavailable")
        let staleSync = NiuNavigationSyncCoordinator()
        _ = staleSync.update(evidence: NiuNavigationAuthorizationEvidence(generation: 2),
                             expectedGeneration: 3)
        check(staleSync.start(now: 0) == .unavailable(.staleGeneration(current: 2, expected: 3)),
              "sync refuses stale generation")
        let deniedSync = NiuNavigationSyncCoordinator()
        _ = deniedSync.update(evidence: NiuNavigationAuthorizationEvidence(generation: 5,
                                                                           navigationSupported: true,
                                                                           busy: true),
                              expectedGeneration: 5)
        check(deniedSync.start(now: 0) == .unavailable(.busy),
              "sync refuses a busy session")

        let sync = NiuNavigationSyncCoordinator()
        _ = sync.update(evidence: NiuNavigationAuthorizationEvidence(generation: 5,
                                                                     navigationSupported: true),
                        expectedGeneration: 5)
        check(sync.start(now: 10) == .pending(generation: 5, attempt: 1, elapsedMilliseconds: 0),
              "sync starts pending on the current generation")
        check(!sync.expireIfNeeded(now: 14.9), "sync does not time out early")
        check(sync.expireIfNeeded(now: 15), "sync times out after five seconds")
        check(sync.phase == .failed(generation: 5, attempt: 1, reason: .timeout),
              "timeout is recorded")
        check(!sync.receive(.confirmed, attempt: 1, generation: 5, now: 15.1),
              "a reply after timeout is rejected")
        check(sync.retry(now: 16) == .pending(generation: 5, attempt: 2, elapsedMilliseconds: 0),
              "user retry starts a new attempt")
        check(!sync.receive(.confirmed, attempt: 1, generation: 5, now: 17),
              "an old attempt reply after retry is rejected")
        check(sync.receive(.confirmed, attempt: 2, generation: 5, now: 17),
              "current attempt confirmation is accepted")
        check(sync.phase == .confirmed(generation: 5, attempt: 2, elapsedMilliseconds: 1000),
              "confirmation keeps elapsed time")
        check(!sync.receive(.confirmed, attempt: 2, generation: 5, now: 18),
              "duplicate confirmation is rejected")

        let deniedReplySync = NiuNavigationSyncCoordinator()
        _ = deniedReplySync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 5,
            navigationSupported: true
        ), expectedGeneration: 5)
        _ = deniedReplySync.start(now: 0)
        check(deniedReplySync.receive(.failed(.denied), attempt: 1, generation: 5, now: 1),
              "denial reply is accepted on the current attempt")
        check(deniedReplySync.phase == .failed(generation: 5, attempt: 1, reason: .denied),
              "denial is recorded as a failed sync")

        let disconnectSync = NiuNavigationSyncCoordinator()
        _ = disconnectSync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 7,
            navigationSupported: true
        ), expectedGeneration: 7)
        _ = disconnectSync.start(now: 0)
        disconnectSync.invalidate(.disconnected)
        check(disconnectSync.phase == .failed(generation: 7, attempt: 1, reason: .disconnected),
              "disconnect invalidates pending sync")
        check(!disconnectSync.receive(.confirmed, attempt: 1, generation: 7, now: 1),
              "late reply after disconnect is ignored")

        let generationSync = NiuNavigationSyncCoordinator()
        _ = generationSync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 7,
            navigationSupported: true
        ), expectedGeneration: 7)
        _ = generationSync.start(now: 0)
        _ = generationSync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 8,
            navigationSupported: true
        ), expectedGeneration: 8)
        check(generationSync.phase == .failed(generation: 7, attempt: 1, reason: .generationChanged),
              "generation change invalidates sync")
        check(!generationSync.receive(.confirmed, attempt: 1, generation: 7, now: 1),
              "old generation reply is ignored")

        let revokeSync = NiuNavigationSyncCoordinator()
        _ = revokeSync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 9,
            navigationSupported: true
        ), expectedGeneration: 9)
        _ = revokeSync.start(now: 0)
        _ = revokeSync.update(evidence: NiuNavigationAuthorizationEvidence(generation: 9,
                                                                           hasSession: false),
                              expectedGeneration: 9)
        check(revokeSync.phase == .failed(generation: 9, attempt: 1, reason: .revoked),
              "session revocation invalidates sync")

        var localSync = NiuNavigationLocalSyncSimulation()
        _ = localSync.start(.success, now: 0)
        check(localSync.tick(now: 0.25) == .running(scenario: .success, elapsedMilliseconds: 250),
              "local sync rehearsal advances with real elapsed time")
        check(localSync.tick(now: 0.5) == .succeeded(elapsedMilliseconds: 500),
              "local sync rehearsal succeeds locally")
        _ = localSync.start(.timeout, now: 10)
        check(localSync.tick(now: 14) == .running(scenario: .timeout, elapsedMilliseconds: 4000),
              "local timeout rehearsal keeps running before five seconds")
        check(localSync.tick(now: 15) == .timedOut(elapsedMilliseconds: 5000),
              "local timeout rehearsal times out at five seconds")

        let stream = NiuNavigationFrameStreamEngine()
        let firstGeneration = stream.start(now: 100)
        let frame1 = NiuNavigationFrame(id: 1, generation: firstGeneration, cadence: .two)
        let frame2 = NiuNavigationFrame(id: 2, generation: firstGeneration, cadence: .two)
        let frame3 = NiuNavigationFrame(id: 3, generation: firstGeneration, cadence: .two)
        check(stream.submit(frame1, now: 100) == .started(frame1),
              "first frame starts immediately")
        check(stream.submit(frame2, now: 100.5) == .queued(frame2, replaced: nil),
              "second frame becomes the single pending frame")
        check(stream.submit(frame3, now: 101) == .queued(frame3, replaced: frame2),
              "newer frame replaces the pending frame")
        check(stream.metrics.droppedFrames == 1,
              "replaced pending frame counts as dropped")
        check(stream.complete(frame2, success: true, now: 100.5) == .ignored(frame2),
              "completion for a replaced frame is ignored")
        check(stream.complete(frame1, success: true, now: 100.25) == .startNext(frame3),
              "completing in-flight work promotes the latest pending frame")
        check(stream.complete(frame3, success: false, now: 101.5) == .finished(frame3),
              "final completion finishes the stream")
        let completedMetrics = stream.metrics
        check(completedMetrics.capturedFrames == 3 && completedMetrics.acceptedFrames == 2,
              "stream metrics count captured and accepted work")
        check(completedMetrics.completedFrames == 2
                && completedMetrics.successfulFrames == 1
                && completedMetrics.failedFrames == 1,
              "stream metrics count success and failure")
        check(completedMetrics.successPercent == 50,
              "success percent uses completed transfers")
        check(completedMetrics.meanLatencyMilliseconds == 375,
              "mean latency includes queue time from capture")

        stream.stop(now: 102)
        check(stream.metrics.successfulFPS(at: 120) == 0.5,
              "successful FPS freezes at stop over monotonic elapsed time")
        check(stream.complete(frame3, success: true, now: 102.1) == .ignored(frame3),
              "late completion after stop is ignored")
        let afterStop = NiuNavigationFrame(id: 4, generation: firstGeneration, cadence: .two)
        let frozenAfterStop = stream.metrics
        check(stream.submit(afterStop, now: 103) == .rejected(afterStop, reason: .notRunning),
              "submission after stop is rejected")
        check(stream.metrics == frozenAfterStop,
              "rejected submission after stop does not mutate metrics")

        let restartedGeneration = stream.start(now: 200)
        check(restartedGeneration == firstGeneration + 1,
              "restart advances the stream generation")
        check(stream.metrics.capturedFrames == 0 && stream.metrics.completedFrames == 0,
              "restart resets stream metrics")
        check(stream.complete(frame1, success: true, now: 200.1) == .ignored(frame1),
              "completion from the previous run is ignored after restart")
        let staleFrame = NiuNavigationFrame(id: 9, generation: firstGeneration, cadence: .one)
        let frozenAfterRestart = stream.metrics
        check(stream.submit(staleFrame, now: 201) == .rejected(staleFrame, reason: .staleGeneration),
              "frame from the previous generation is rejected")
        check(stream.metrics == frozenAfterRestart,
              "rejected stale submission does not mutate metrics")

        let abandon = NiuNavigationFrameStreamEngine()
        let abandonGeneration = abandon.start(now: 0)
        let abandon1 = NiuNavigationFrame(id: 1, generation: abandonGeneration, cadence: .two)
        let abandon2 = NiuNavigationFrame(id: 2, generation: abandonGeneration, cadence: .two)
        let abandon3 = NiuNavigationFrame(id: 3, generation: abandonGeneration, cadence: .two)
        _ = abandon.submit(abandon1, now: 0)
        _ = abandon.submit(abandon2, now: 0.1)
        _ = abandon.submit(abandon3, now: 0.2)
        abandon.stop(now: 1)
        check(abandon.metrics.droppedFrames == 3,
              "stop counts replaced pending, in-flight and pending as dropped")
        check(abandon.metrics.completedFrames == 0,
              "stop does not complete abandoned work")
        let frozenAbandon = abandon.metrics
        abandon.stop(now: 2)
        check(abandon.metrics == frozenAbandon,
              "repeated stop keeps metrics frozen")

        let capabilityLossSync = NiuNavigationSyncCoordinator()
        _ = capabilityLossSync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 11,
            navigationSupported: true
        ), expectedGeneration: 11)
        _ = capabilityLossSync.start(now: 0)
        _ = capabilityLossSync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 11,
            navigationSupported: false
        ), expectedGeneration: 11)
        check(capabilityLossSync.phase == .failed(generation: 11, attempt: 1, reason: .capabilityLost),
              "capability loss invalidates a pending sync")

        let transportLossSync = NiuNavigationSyncCoordinator()
        _ = transportLossSync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 12,
            navigationSupported: true,
            rateReady: true
        ), expectedGeneration: 12)
        check(transportLossSync.start(now: 0) == .confirmed(generation: 12,
                                                            attempt: 0,
                                                            elapsedMilliseconds: 0),
              "ready evidence confirms without an attempt")
        _ = transportLossSync.update(evidence: NiuNavigationAuthorizationEvidence(
            generation: 12,
            navigationSupported: true,
            transportReady: false
        ), expectedGeneration: 12)
        check(transportLossSync.phase == .failed(generation: 12, attempt: 0, reason: .transportLost),
              "transport loss invalidates a confirmed sync")

        var streamLog = NiuBLEDiagnosticLog(capacity: 8)
        let streamLogEvent = NiuBLEDiagnosticLog.Event.navigationStream(
            NiuNavigationStreamLog(local: true, phase: .stopped, completedFrames: 7))
        streamLog.record(streamLogEvent, at: Date(timeIntervalSince1970: 20))
        check(streamLog.entries.last?.event == streamLogEvent,
              "continuous stream summary is recorded")
        check(streamLog.rxBytes == 0 && streamLog.txWrites == 0,
              "continuous stream summary produces no RX or TX totals")

        // MARK: Live vehicle adapter host integration (injected doubles only)

        var liveNow: TimeInterval = 0
        let livePolicy = NiuVehicleAuthorizationPolicy(maximumAttempts: 3,
                                                       responseTimeout: 5,
                                                       initialBackoff: 1,
                                                       maximumBackoff: 4)
        let livePeer = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let liveContext = NiuLiveVehicleConnectionContext(peerIdentifier: livePeer,
                                                          connectionGeneration: 7,
                                                          protocolVersion: 21)
        let projectionMarker = MockCapabilityMarker()
        let navigationMarker = MockCapabilityMarker()

        // No factory installed: a distinct missing-SDK state, never a denial and
        // never a fallback to offline data.
        let missingFactoryController = NiuLiveVehicleSessionController(policy: livePolicy,
                                                                       timeSource: { liveNow })
        check(missingFactoryController.start(context: liveContext, gate: .ready) == .noFactory,
              "live session reports a missing SDK factory")
        check(missingFactoryController.state == .sdkMissing,
              "missing SDK is a distinct state")
        check(missingFactoryController.session == nil,
              "missing SDK publishes no session")
        check(NiuLiveRouteSession.live(missingFactoryController.state) == .unavailable,
              "missing SDK routes as unavailable")

        // Gate checks: no connected/matched/notification-ready start.
        let emptyFactory = MockLiveAdapterFactory()
        let gateController = NiuLiveVehicleSessionController(factory: emptyFactory,
                                                             policy: livePolicy,
                                                             timeSource: { liveNow })
        check(gateController.start(context: liveContext, gate: .notConnected)
                == .gate(.notConnected),
              "live session refuses start without a connection")
        check(gateController.start(context: liveContext, gate: .notificationsInactive)
                == .gate(.notificationsInactive),
              "live session refuses start without active notifications")
        check(gateController.start(context: liveContext, gate: .notMatched)
                == .gate(.notMatched),
              "live session refuses start without a matched service")
        check(gateController.state == .notReady, "gate refusal is a distinct state")
        check(emptyFactory.contexts.isEmpty, "gate refusal never asks the factory")

        check(gateController.start(context: liveContext, gate: .ready) == .factoryDeclined,
              "installed factory may decline the context")
        check(gateController.state == .unavailable, "declined factory is unavailable")

        // A provider that is not live, or bound to another generation, is never
        // submitted to.
        let liveMismatchedProvider = MockAuthorizationProvider(isLiveAuthorizedAdapter: true,
                                                               authorizedConnectionGeneration: 8)
        let mismatchedFactory = MockLiveAdapterFactory()
        mismatchedFactory.session = MockLiveAdapterSession(
            authorizationProvider: liveMismatchedProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let mismatchedController = NiuLiveVehicleSessionController(factory: mismatchedFactory,
                                                                   policy: livePolicy,
                                                                   timeSource: { liveNow })
        check(mismatchedController.start(context: liveContext, gate: .ready)
                == .providerMismatch,
              "live session rejects a provider bound to another generation")
        check(liveMismatchedProvider.requests.isEmpty,
              "mismatched provider receives no authorization request")
        check(mismatchedController.capabilities.isEmpty,
              "mismatched provider publishes no capability")

        let wrongBindingProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let wrongBindingFactory = MockLiveAdapterFactory()
        wrongBindingFactory.rebindToContext = false
        wrongBindingFactory.session = MockLiveAdapterSession(
            authorizationProvider: wrongBindingProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let wrongBindingController = NiuLiveVehicleSessionController(factory: wrongBindingFactory,
                                                                    policy: livePolicy,
                                                                    timeSource: { liveNow })
        check(wrongBindingController.start(context: liveContext, gate: .ready)
                == .providerMismatch,
              "live session rejects a session bound to another connection")
        check(wrongBindingProvider.requests.isEmpty,
              "session bound to another connection receives no request")

        // Unsupported context: zero generation and unknown protocol never reach
        // the factory.
        let zeroGenerationFactory = MockLiveAdapterFactory()
        zeroGenerationFactory.session = MockLiveAdapterSession(
            authorizationProvider: MockAuthorizationProvider(authorizedConnectionGeneration: 0),
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let zeroGenerationController = NiuLiveVehicleSessionController(
            factory: zeroGenerationFactory,
            policy: livePolicy,
            timeSource: { liveNow })
        let zeroGenerationContext = NiuLiveVehicleConnectionContext(peerIdentifier: livePeer,
                                                                    connectionGeneration: 0,
                                                                    protocolVersion: 21)
        check(zeroGenerationController.start(context: zeroGenerationContext, gate: .ready)
                == .unsupportedContext,
              "live session rejects a zero connection generation")
        check(zeroGenerationFactory.contexts.isEmpty,
              "zero generation never asks the factory")

        let unknownProtocolFactory = MockLiveAdapterFactory()
        unknownProtocolFactory.session = MockLiveAdapterSession(
            authorizationProvider: MockAuthorizationProvider(authorizedConnectionGeneration: 7),
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let unknownProtocolController = NiuLiveVehicleSessionController(
            factory: unknownProtocolFactory,
            policy: livePolicy,
            timeSource: { liveNow })
        let unknownProtocolContext = NiuLiveVehicleConnectionContext(peerIdentifier: livePeer,
                                                                     connectionGeneration: 7,
                                                                     protocolVersion: 30)
        check(unknownProtocolController.start(context: unknownProtocolContext, gate: .ready)
                == .unsupportedContext,
              "live session rejects an unknown protocol version")
        check(unknownProtocolFactory.contexts.isEmpty,
              "unknown protocol never asks the factory")

        // Session cleanup runs at most once on disconnect.
        liveNow = 0
        let cleanupProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let cleanupSession = MockLiveAdapterSession(
            authorizationProvider: cleanupProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let cleanupFactory = MockLiveAdapterFactory()
        cleanupFactory.session = cleanupSession
        let cleanupController = NiuLiveVehicleSessionController(factory: cleanupFactory,
                                                                policy: livePolicy,
                                                                timeSource: { liveNow })
        cleanupController.connectionValidator = { true }
        _ = cleanupController.start(context: liveContext, gate: .ready)
        cleanupProvider.respondToLast(.granted)
        check(cleanupController.state.isAuthorized, "cleanup fixture is authorized")
        cleanupController.connectionLost()
        check(cleanupSession.cleanupCount == 1,
              "session cleanup runs once on disconnect")
        cleanupController.connectionLost()
        check(cleanupSession.cleanupCount == 1,
              "repeated disconnect does not clean up twice")

        // The provider instance must stay identical; a swapped provider revokes.
        liveNow = 0
        let liveIdentityProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let swappedProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let identitySession = MockLiveAdapterSession(
            authorizationProvider: liveIdentityProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let identityFactory = MockLiveAdapterFactory()
        identityFactory.session = identitySession
        let identityController = NiuLiveVehicleSessionController(factory: identityFactory,
                                                                 policy: livePolicy,
                                                                 timeSource: { liveNow })
        identityController.connectionValidator = { true }
        _ = identityController.start(context: liveContext, gate: .ready)
        liveIdentityProvider.respondToLast(.granted)
        check(identityController.state.isAuthorized, "identity fixture is authorized")
        identitySession.authorizationProvider = swappedProvider
        identityController.tick(now: liveNow)
        check(identityController.state == .expired,
              "a swapped provider instance revokes the session")
        check(identitySession.cleanupCount == 1,
              "revocation cleans up the bound session once")

        // Replacing or uninstalling the factory stops the old binding and a fresh
        // factory can bind again.
        liveNow = 0
        let replacedProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let replacedSession = MockLiveAdapterSession(
            authorizationProvider: replacedProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let replacedFactory = MockLiveAdapterFactory()
        replacedFactory.session = replacedSession
        let replacementController = NiuLiveVehicleSessionController(factory: replacedFactory,
                                                                    policy: livePolicy,
                                                                    timeSource: { liveNow })
        replacementController.connectionValidator = { true }
        _ = replacementController.start(context: liveContext, gate: .ready)
        replacedProvider.respondToLast(.granted)
        check(replacementController.state.isAuthorized,
              "factory replacement fixture is authorized")
        let freshProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let freshSession = MockLiveAdapterSession(
            authorizationProvider: freshProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let freshFactory = MockLiveAdapterFactory()
        freshFactory.session = freshSession
        replacementController.updateFactory(freshFactory)
        check(replacementController.state == .idle,
              "factory replacement returns to an idle start state")
        check(replacementController.session == nil,
              "factory replacement detaches the old session")
        check(replacedSession.cleanupCount == 1,
              "factory replacement cleans up the old session once")
        check(replacementController.start(context: liveContext, gate: .ready) == nil,
              "a fresh factory can start a new binding")
        freshProvider.respondToLast(.granted)
        check(replacementController.state == .authorized(attempts: 1,
                                                         capabilities: .projectionStatus),
              "fresh binding reaches an authorized result")
        check(freshSession.cleanupCount == 0,
              "fresh binding is not cleaned up prematurely")
        replacementController.updateFactory(nil)
        check(replacementController.state == .sdkMissing,
              "factory uninstall stops the binding and reports the missing SDK")
        check(freshSession.cleanupCount == 1,
              "factory uninstall cleans up the live session once")

        // A declared capability without its object is refused instead of
        // publishing a half-available session.
        let incompleteProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let incompleteFactory = MockLiveAdapterFactory()
        incompleteFactory.session = MockLiveAdapterSession(
            authorizationProvider: incompleteProvider,
            capabilities: [.projectionStatus, .bluetoothNavigation],
            projectionStatusSource: projectionMarker)
        let incompleteController = NiuLiveVehicleSessionController(factory: incompleteFactory,
                                                                   policy: livePolicy,
                                                                   timeSource: { liveNow })
        check(incompleteController.start(context: liveContext, gate: .ready)
                == .capabilityIncomplete,
              "live session refuses an incomplete capability set")
        check(incompleteController.state == .unavailable,
              "incomplete capability session is unavailable")
        check(incompleteProvider.requests.isEmpty,
              "incomplete capability never starts authorization")

        // Wi-Fi-only success: projection routes work without any BLE image object.
        let wifiProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let wifiSession = MockLiveAdapterSession(authorizationProvider: wifiProvider,
                                                 capabilities: .projectionStatus,
                                                 projectionStatusSource: projectionMarker)
        let wifiFactory = MockLiveAdapterFactory()
        wifiFactory.session = wifiSession
        let wifiController = NiuLiveVehicleSessionController(factory: wifiFactory,
                                                             policy: livePolicy,
                                                             timeSource: { liveNow })
        wifiController.connectionValidator = { true }
        check(wifiController.start(context: liveContext, gate: .ready) == nil,
              "Wi-Fi-only live session starts")
        check(wifiController.state == .requesting(attempt: 1),
              "live session waits for the first live reply")
        check(wifiController.capabilities.isEmpty,
              "pending live session publishes no capability")
        check(wifiProvider.lastRequest?.identity.connectionGeneration == 7,
              "live request is bound to the connection generation")
        check(wifiProvider.lastRequest?.origin == .liveAuthorizedAdapter,
              "live request is typed as a live adapter request")
        wifiProvider.respondToLast(.granted)
        check(wifiController.state == .authorized(attempts: 1,
                                                  capabilities: .projectionStatus),
              "live grant publishes the projection-only capability")
        check(wifiController.capabilities == .projectionStatus,
              "authorized live session exposes the granted capability")
        check(wifiController.session === wifiSession,
              "authorized session keeps the injected session")
        let wifiPlan = NiuLiveRoutePlanner.plan(session: .live(wifiController.state))
        check(wifiPlan.count == 4, "route plan always covers four routes")
        check(wifiPlan.first { $0.route == .phoneHotspot }?.outcome == .authorized,
              "hotspot route is available with a projection capability")
        check(wifiPlan.first { $0.route == .joinedNetwork }?.outcome == .authorized,
              "joined network route is available with a projection capability")
        check(wifiPlan.first { $0.route == .bleImage }?.outcome == .missingCapability,
              "Wi-Fi-only session reports the missing BLE image capability")
        check(wifiPlan.first { $0.route == .wifiDirect }?.outcome == .manualNetworkOnly,
              "iOS Wi-Fi Direct stays manual only")
        let androidWifiPlan = NiuLiveRoutePlanner.plan(session: .live(wifiController.state),
                                                       platform: .android)
        check(androidWifiPlan.first { $0.route == .wifiDirect }?.outcome == .systemRoute,
              "Android Wi-Fi Direct uses the system route, not authorization")

        // Full capability routing including the BLE image route.
        let fullProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let fullSession = MockLiveAdapterSession(authorizationProvider: fullProvider,
                                                 capabilities: .all,
                                                 projectionStatusSource: projectionMarker,
                                                 bluetoothNavigationSource: navigationMarker)
        let fullFactory = MockLiveAdapterFactory()
        fullFactory.session = fullSession
        let fullController = NiuLiveVehicleSessionController(factory: fullFactory,
                                                             policy: livePolicy,
                                                             timeSource: { liveNow })
        fullController.connectionValidator = { true }
        _ = fullController.start(context: liveContext, gate: .ready)
        fullProvider.respondToLast(.granted)
        check(fullController.state == .authorized(attempts: 1, capabilities: .all),
              "live grant publishes all declared capabilities")
        let fullPlan = NiuLiveRoutePlanner.plan(session: .live(fullController.state))
        check(fullPlan.first { $0.route == .bleImage }?.outcome == .authorized,
              "BLE image route is available with a navigation capability")

        // Real-style Kqi start: a live adapter that is not authorized yet but is
        // explicitly ready for this exact generation must receive its first
        // handshake. Readiness is not authorization and publishes nothing.
        liveNow = 0
        let pendingAuthProvider = MockAuthorizationProvider(
            isLiveAuthorizedAdapter: true,
            authorizedConnectionGeneration: nil,
            readyToAuthenticateGeneration: 7)
        let pendingAuthSession = MockLiveAdapterSession(
            authorizationProvider: pendingAuthProvider,
            capabilities: [])
        pendingAuthSession.authorizedCapabilityContribution =
            NiuLiveVehicleAuthorizedCapabilities(
                capabilities: .bluetoothNavigation,
                bluetoothNavigationSource: MockCapabilityMarker())
        let pendingAuthFactory = MockLiveAdapterFactory()
        pendingAuthFactory.session = pendingAuthSession
        let pendingAuthController = NiuLiveVehicleSessionController(
            factory: pendingAuthFactory,
            policy: livePolicy,
            timeSource: { liveNow })
        pendingAuthController.connectionValidator = { true }
        check(pendingAuthController.start(context: liveContext, gate: .ready) == nil,
              "real-style start dispatches the first handshake before authorization")
        check(pendingAuthProvider.requests.count == 1,
              "pre-authorization provider receives one handshake request")
        check(pendingAuthProvider.lastRequest?.identity.connectionGeneration == 7,
              "first handshake is bound to the current connection generation")
        check(pendingAuthController.state == .requesting(attempt: 1),
              "pre-authorization start is pending, never authorized")
        check(pendingAuthController.capabilities.isEmpty,
              "a pending handshake publishes no capability")
        check(pendingAuthController.bluetoothNavigationSource == nil,
              "a pending handshake binds no delayed source")
        check(pendingAuthSession.authorizedCapabilityCallCount == 0,
              "post-authorization capabilities are not queried before a grant")

        // A grant that does not establish authorization fails closed.
        pendingAuthProvider.respondToLast(.granted)
        check(pendingAuthProvider.authorizedConnectionGeneration == nil,
              "fake grant did not claim an authorized generation")
        check(pendingAuthController.state == .expired,
              "grant without established authorization expires")
        check(pendingAuthController.capabilities.isEmpty,
              "unverified grant publishes no capability")
        check(pendingAuthController.bluetoothNavigationSource == nil,
              "unverified grant binds no delayed source")
        check(pendingAuthController.session == nil,
              "unverified grant detaches the session")

        // Authorized success binds the capability that only exists afterwards.
        liveNow = 0
        let kqiStyleProvider = MockAuthorizationProvider(
            isLiveAuthorizedAdapter: true,
            authorizedConnectionGeneration: nil,
            readyToAuthenticateGeneration: 7)
        let kqiStyleNavigationMarker = MockCapabilityMarker()
        let kqiStyleSession = MockLiveAdapterSession(
            authorizationProvider: kqiStyleProvider,
            capabilities: [])
        kqiStyleSession.authorizedCapabilityContribution =
            NiuLiveVehicleAuthorizedCapabilities(
                capabilities: .bluetoothNavigation,
                bluetoothNavigationSource: kqiStyleNavigationMarker)
        let kqiStyleFactory = MockLiveAdapterFactory()
        kqiStyleFactory.session = kqiStyleSession
        let kqiStyleController = NiuLiveVehicleSessionController(
            factory: kqiStyleFactory,
            policy: livePolicy,
            timeSource: { liveNow })
        kqiStyleController.connectionValidator = { true }
        _ = kqiStyleController.start(context: liveContext, gate: .ready)
        kqiStyleProvider.grant(establishingGeneration: 7)
        check(kqiStyleController.state
                == .authorized(attempts: 1, capabilities: .bluetoothNavigation),
              "verified grant publishes the post-authorization capability")
        check(kqiStyleController.capabilities == .bluetoothNavigation,
              "post-authorization capability is exposed once")
        check(kqiStyleController.bluetoothNavigationSource === kqiStyleNavigationMarker,
              "delayed navigation source is bound from the authorized session")
        check(kqiStyleSession.authorizedCapabilityCallCount == 1,
              "post-authorization hook runs once per accepted grant")
        let kqiStylePlan = NiuLiveRoutePlanner.plan(session: .live(kqiStyleController.state))
        check(kqiStylePlan.first { $0.route == .bleImage }?.outcome == .authorized,
              "delayed BLE image capability routes as authorized")
        check(kqiStylePlan.first { $0.route == .phoneHotspot }?.outcome == .missingCapability,
              "authorization-only projection still reports the missing capability")

        // Authorization-only is valid: no capability and no fabricated source.
        let authOnlyProvider = MockAuthorizationProvider(
            isLiveAuthorizedAdapter: true,
            authorizedConnectionGeneration: nil,
            readyToAuthenticateGeneration: 7)
        let authOnlyFactory = MockLiveAdapterFactory()
        authOnlyFactory.session = MockLiveAdapterSession(
            authorizationProvider: authOnlyProvider,
            capabilities: [])
        let authOnlyController = NiuLiveVehicleSessionController(
            factory: authOnlyFactory,
            policy: livePolicy,
            timeSource: { liveNow })
        authOnlyController.connectionValidator = { true }
        _ = authOnlyController.start(context: liveContext, gate: .ready)
        authOnlyProvider.grant(establishingGeneration: 7)
        check(authOnlyController.state == .authorized(attempts: 1, capabilities: []),
              "authorization without business capabilities is still authorized")
        check(authOnlyController.capabilities.isEmpty &&
                authOnlyController.bluetoothNavigationSource == nil &&
                authOnlyController.projectionStatusSource == nil,
              "authorization-only session publishes no invented capability")

        // A late grant after the connection is gone must not bind anything.
        liveNow = 0
        let lateAuthProvider = MockAuthorizationProvider(
            isLiveAuthorizedAdapter: true,
            authorizedConnectionGeneration: nil,
            readyToAuthenticateGeneration: 7)
        let lateAuthSession = MockLiveAdapterSession(
            authorizationProvider: lateAuthProvider,
            capabilities: [])
        lateAuthSession.authorizedCapabilityContribution =
            NiuLiveVehicleAuthorizedCapabilities(
                capabilities: .bluetoothNavigation,
                bluetoothNavigationSource: MockCapabilityMarker())
        let lateAuthFactory = MockLiveAdapterFactory()
        lateAuthFactory.session = lateAuthSession
        let lateAuthController = NiuLiveVehicleSessionController(
            factory: lateAuthFactory,
            policy: livePolicy,
            timeSource: { liveNow })
        lateAuthController.connectionValidator = { true }
        _ = lateAuthController.start(context: liveContext, gate: .ready)
        lateAuthController.connectionLost()
        lateAuthProvider.grant(establishingGeneration: 7)
        check(lateAuthController.state == .disconnected,
              "late grant after connection loss stays disconnected")
        check(lateAuthController.capabilities.isEmpty,
              "late grant binds no capability")
        check(lateAuthSession.authorizedCapabilityCallCount == 0,
              "late grant never queries post-authorization capabilities")

        // A first handshake that times out can retry; cancellation is scoped to
        // one attempt instead of permanently disabling the provider.
        liveNow = 0
        let retryFirstAuthPolicy = NiuVehicleAuthorizationPolicy(
            maximumAttempts: 3,
            responseTimeout: 1,
            initialBackoff: 0.5,
            maximumBackoff: 0.5)
        let retryFirstAuthProvider = MockAuthorizationProvider(
            isLiveAuthorizedAdapter: true,
            authorizedConnectionGeneration: nil,
            readyToAuthenticateGeneration: 7)
        let retryFirstAuthFactory = MockLiveAdapterFactory()
        retryFirstAuthFactory.session = MockLiveAdapterSession(
            authorizationProvider: retryFirstAuthProvider,
            capabilities: [])
        let retryFirstAuthController = NiuLiveVehicleSessionController(
            factory: retryFirstAuthFactory,
            policy: retryFirstAuthPolicy,
            timeSource: { liveNow })
        retryFirstAuthController.connectionValidator = { true }
        _ = retryFirstAuthController.start(context: liveContext, gate: .ready)
        liveNow = 1
        retryFirstAuthController.tick(now: liveNow)
        check(retryFirstAuthController.state == .waitingToRetry(nextAttempt: 2),
              "timed-out first handshake schedules a retry")
        liveNow = 1.5
        retryFirstAuthController.tick(now: liveNow)
        check(retryFirstAuthProvider.requests.count == 2,
              "retry reaches the provider after a timed-out first handshake")
        retryFirstAuthProvider.grant(establishingGeneration: 7)
        check(retryFirstAuthController.state == .authorized(attempts: 2, capabilities: []),
              "retried first handshake can establish authorization")

        // Existing unauthorized generic providers keep the strict requirement:
        // no readiness means no request is ever dispatched.
        let strictProvider = MockAuthorizationProvider(
            isLiveAuthorizedAdapter: true,
            authorizedConnectionGeneration: nil,
            readyToAuthenticateGeneration: nil)
        let strictFactory = MockLiveAdapterFactory()
        strictFactory.session = MockLiveAdapterSession(
            authorizationProvider: strictProvider,
            capabilities: [])
        let strictController = NiuLiveVehicleSessionController(
            factory: strictFactory,
            policy: livePolicy,
            timeSource: { liveNow })
        check(strictController.start(context: liveContext, gate: .ready)
                == .providerMismatch,
              "generic unauthenticated provider still requires prior authorization")
        check(strictProvider.requests.isEmpty,
              "strict provider receives no pre-authorization request")

        // A grant that arrives after the host binding is gone must not publish.
        let staleGrantProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let staleGrantFactory = MockLiveAdapterFactory()
        staleGrantFactory.session = MockLiveAdapterSession(
            authorizationProvider: staleGrantProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let staleGrantController = NiuLiveVehicleSessionController(factory: staleGrantFactory,
                                                                   policy: livePolicy,
                                                                   timeSource: { liveNow })
        var staleBindingLive = true
        staleGrantController.connectionValidator = { staleBindingLive }
        _ = staleGrantController.start(context: liveContext, gate: .ready)
        staleBindingLive = false
        staleGrantProvider.respondToLast(.granted)
        check(staleGrantController.state == .expired,
              "a grant after connection loss expires instead of publishing")
        check(staleGrantController.capabilities.isEmpty,
              "expired grant publishes no capability")
        check(staleGrantController.session == nil,
              "expired grant detaches the session")

        // The provider losing liveness after a grant revokes it on the next tick.
        let revokeProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let revokeFactory = MockLiveAdapterFactory()
        revokeFactory.session = MockLiveAdapterSession(
            authorizationProvider: revokeProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let revokeController = NiuLiveVehicleSessionController(factory: revokeFactory,
                                                               policy: livePolicy,
                                                               timeSource: { liveNow })
        revokeController.connectionValidator = { true }
        _ = revokeController.start(context: liveContext, gate: .ready)
        revokeProvider.respondToLast(.granted)
        check(revokeController.state.isAuthorized, "revocation fixture is authorized")
        revokeProvider.authorizedConnectionGeneration = 8
        revokeController.tick(now: liveNow)
        check(revokeController.state == .expired,
              "provider generation drift expires an authorized session")
        check(revokeController.session == nil,
              "generation drift detaches the session")

        // Bindings are rechecked on the tick even without a provider change.
        let contextDriftProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let contextDriftFactory = MockLiveAdapterFactory()
        contextDriftFactory.session = MockLiveAdapterSession(
            authorizationProvider: contextDriftProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let contextDriftController = NiuLiveVehicleSessionController(factory: contextDriftFactory,
                                                                     policy: livePolicy,
                                                                     timeSource: { liveNow })
        var contextDriftLive = true
        contextDriftController.connectionValidator = { contextDriftLive }
        _ = contextDriftController.start(context: liveContext, gate: .ready)
        contextDriftProvider.respondToLast(.granted)
        contextDriftLive = false
        contextDriftController.tick(now: liveNow)
        check(contextDriftController.state == .expired,
              "host binding drift expires an authorized session")

        // Denial is terminal and never retries or publishes.
        let denialProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let denialFactory = MockLiveAdapterFactory()
        denialFactory.session = MockLiveAdapterSession(
            authorizationProvider: denialProvider,
            capabilities: .bluetoothNavigation,
            bluetoothNavigationSource: navigationMarker)
        let denialController = NiuLiveVehicleSessionController(factory: denialFactory,
                                                               policy: livePolicy,
                                                               timeSource: { liveNow })
        denialController.connectionValidator = { true }
        _ = denialController.start(context: liveContext, gate: .ready)
        denialProvider.respondToLast(.denied)
        check(denialController.state == .denied(attempt: 1),
              "vehicle denial is terminal")
        check(denialController.capabilities.isEmpty,
              "vehicle denial publishes no capability")
        let deniedRoute = NiuLiveRoutePlanner.plan(session: .live(denialController.state))
        check(deniedRoute.first { $0.route == .bleImage }?.outcome == .denied,
              "denied session routes as denied")
        denialController.tick(now: liveNow + 100)
        check(denialController.state == .denied(attempt: 1),
              "denial never retries on tick")

        // Local credential-vault bind failures share the terminal denied
        // cleanup and route, but keep their own fixed log reasons and never
        // claim the vehicle rejected the authorization.
        liveNow = 0
        for failure in [NiuVehicleAuthorizationLocalFailure.savedCredentialUnavailable,
                        .credentialMismatch,
                        .peerMismatch,
                        .bindingSaveFailed] {
            let localDenialProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
            let localDenialFactory = MockLiveAdapterFactory()
            let localDenialSession = MockLiveAdapterSession(
                authorizationProvider: localDenialProvider,
                capabilities: .all,
                projectionStatusSource: projectionMarker,
                bluetoothNavigationSource: navigationMarker)
            localDenialFactory.session = localDenialSession
            let localDenialController = NiuLiveVehicleSessionController(
                factory: localDenialFactory,
                policy: livePolicy,
                timeSource: { liveNow })
            localDenialController.connectionValidator = { true }
            _ = localDenialController.start(context: liveContext, gate: .ready)
            localDenialProvider.respondToLast(.deniedLocally(failure))
            check(localDenialController.state == .denied(attempt: 1),
                  "local bind failure \(failure) is denied on the first attempt")
            check(localDenialController.capabilities.isEmpty &&
                  localDenialController.projectionStatusSource == nil &&
                  localDenialController.bluetoothNavigationSource == nil,
                  "local bind failure \(failure) publishes no granted capability")
            check(localDenialController.session == nil &&
                  localDenialSession.cleanupCount == 1,
                  "local bind failure \(failure) cleans up the session once")
            check(localDenialController.trace.last?.reason == failure.logReason &&
                  !localDenialController.trace.contains { $0.reason == .responseDenied },
                  "local bind failure \(failure) exports only its fixed reason")
            check(NiuLiveRouteSession.live(localDenialController.state) == .denied,
                  "local bind failure \(failure) maps to the same denied route")
            liveNow += 100
            localDenialController.tick(now: liveNow)
            check(localDenialController.state == .denied(attempt: 1) &&
                  localDenialProvider.requests.count == 1,
                  "local bind failure \(failure) never retries")
        }

        // Transient failure retries through the engine's bounded backoff.
        liveNow = 0
        let retryLiveProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let retryLiveFactory = MockLiveAdapterFactory()
        retryLiveFactory.session = MockLiveAdapterSession(
            authorizationProvider: retryLiveProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let retryLiveController = NiuLiveVehicleSessionController(factory: retryLiveFactory,
                                                                  policy: livePolicy,
                                                                  timeSource: { liveNow })
        retryLiveController.connectionValidator = { true }
        _ = retryLiveController.start(context: liveContext, gate: .ready)
        retryLiveProvider.respondToLast(.transientFailure)
        check(retryLiveController.state == .waitingToRetry(nextAttempt: 2),
              "transient live failure schedules a retry")
        liveNow = 1
        retryLiveController.tick(now: liveNow)
        check(retryLiveController.state == .requesting(attempt: 2),
              "live retry dispatches after the backoff")
        retryLiveProvider.respondToLast(.granted)
        check(retryLiveController.state == .authorized(attempts: 2,
                                                       capabilities: .projectionStatus),
              "live retry can still reach an authorized result")

        // Timeouts exhaust the bounded attempts and never publish.
        liveNow = 0
        let timeoutLivePolicy = NiuVehicleAuthorizationPolicy(maximumAttempts: 3,
                                                              responseTimeout: 1,
                                                              initialBackoff: 0.5,
                                                              maximumBackoff: 0.5)
        let timeoutLiveProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let timeoutLiveFactory = MockLiveAdapterFactory()
        timeoutLiveFactory.session = MockLiveAdapterSession(
            authorizationProvider: timeoutLiveProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let timeoutLiveController = NiuLiveVehicleSessionController(factory: timeoutLiveFactory,
                                                                    policy: timeoutLivePolicy,
                                                                    timeSource: { liveNow })
        timeoutLiveController.connectionValidator = { true }
        _ = timeoutLiveController.start(context: liveContext, gate: .ready)
        for instant in [1.0, 1.5, 2.5, 3.0, 4.0] {
            liveNow = instant
            timeoutLiveController.tick(now: liveNow)
        }
        check(timeoutLiveController.state == .exhausted(attempts: 3),
              "live timeouts exhaust three attempts")
        check(timeoutLiveController.session == nil,
              "exhausted live session detaches the session")

        // Disconnect detaches exactly once and releases the session.
        liveNow = 0
        let disconnectProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let disconnectFactory = MockLiveAdapterFactory()
        var disconnectSession: MockLiveAdapterSession? = MockLiveAdapterSession(
            authorizationProvider: disconnectProvider,
            capabilities: .all,
            projectionStatusSource: projectionMarker,
            bluetoothNavigationSource: navigationMarker)
        weak var weakDisconnectSession = disconnectSession
        disconnectFactory.session = disconnectSession
        let disconnectController = NiuLiveVehicleSessionController(factory: disconnectFactory,
                                                                   policy: livePolicy,
                                                                   timeSource: { liveNow })
        disconnectController.connectionValidator = { true }
        _ = disconnectController.start(context: liveContext, gate: .ready)
        disconnectProvider.respondToLast(.granted)
        check(disconnectController.state.isAuthorized, "disconnect fixture is authorized")
        disconnectFactory.session = nil
        disconnectSession = nil
        check(weakDisconnectSession != nil, "session stays retained by the controller")
        disconnectController.connectionLost()
        check(disconnectController.state == .disconnected,
              "connection loss is a distinct disconnected state")
        check(disconnectController.session == nil,
              "connection loss detaches the session")
        check(disconnectController.capabilities.isEmpty,
              "connection loss clears published capabilities")
        check(weakDisconnectSession == nil,
              "connection loss releases the injected session exactly once")
        disconnectController.connectionLost()
        check(disconnectController.state == .disconnected,
              "repeated connection loss is idempotent")
        let disconnectedRoute = NiuLiveRoutePlanner.plan(
            session: .live(disconnectController.state))
        check(disconnectedRoute.first { $0.route == .phoneHotspot }?.outcome == .ended,
              "disconnected session routes as ended")

        // Cancellation and disposal both clear the session and are idempotent.
        liveNow = 0
        let cancelProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let cancelFactory = MockLiveAdapterFactory()
        cancelFactory.session = MockLiveAdapterSession(
            authorizationProvider: cancelProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let cancelController = NiuLiveVehicleSessionController(factory: cancelFactory,
                                                               policy: livePolicy,
                                                               timeSource: { liveNow })
        _ = cancelController.start(context: liveContext, gate: .ready)
        cancelController.cancel()
        check(cancelController.state == .cancelled, "live cancel is a distinct state")
        check(cancelController.session == nil, "live cancel detaches the session")
        cancelController.cancel()
        check(cancelController.state == .cancelled, "repeated cancel is idempotent")

        let disposeProvider = MockAuthorizationProvider(authorizedConnectionGeneration: 7)
        let disposeFactory = MockLiveAdapterFactory()
        disposeFactory.session = MockLiveAdapterSession(
            authorizationProvider: disposeProvider,
            capabilities: .projectionStatus,
            projectionStatusSource: projectionMarker)
        let disposeController = NiuLiveVehicleSessionController(factory: disposeFactory,
                                                               policy: livePolicy,
                                                               timeSource: { liveNow })
        disposeController.connectionValidator = { true }
        _ = disposeController.start(context: liveContext, gate: .ready)
        disposeProvider.respondToLast(.granted)
        disposeController.dispose()
        check(disposeController.state == .cancelled,
              "disposal ends an authorized session")
        check(disposeController.session == nil && disposeController.capabilities.isEmpty,
              "disposal clears the session and capabilities")
        check(disposeController.start(context: liveContext, gate: .ready) == .disposed,
              "a disposed controller refuses to start")
        disposeController.dispose()

        // Offline isolation: the simulator's success never maps to a live route,
        // and live mapping never produces the offline route session.
        let offlineRouteSimulation = NiuVehicleAuthorizationSimulation.run(.success)
        check(offlineRouteSimulation.succeededOffline,
              "offline route fixture is an offline success")
        let offlinePlan = NiuLiveRoutePlanner.plan(session: .offlineSimulation)
        check(offlinePlan.filter { $0.route != .wifiDirect }
                .allSatisfy { $0.outcome == .offlinePreviewOnly },
              "offline simulation never drives a real projection or BLE route")
        check(offlinePlan.first { $0.route == .wifiDirect }?.outcome == .manualNetworkOnly,
              "offline simulation leaves Wi-Fi Direct manual only")
        for state in [NiuLiveVehicleSessionState.idle,
                      .sdkMissing,
                      .notReady,
                      .unavailable,
                      .requesting(attempt: 1),
                      .waitingToRetry(nextAttempt: 2),
                      .authorized(attempts: 1, capabilities: .all),
                      .denied(attempt: 1),
                      .exhausted(attempts: 3),
                      .cancelled,
                      .expired,
                      .disconnected] {
            check(NiuLiveRouteSession.live(state) != .offlineSimulation,
                  "live state \(state) never maps to the offline route session")
        }
        let hypotheticalPlans = [NiuLiveAdapterCapabilitySet.projectionStatus, .all].map {
            NiuLiveRoutePlanner.plan(session: .authorized(capabilities: $0))
        }
        check(hypotheticalPlans[0].first { $0.route == .bleImage }?.outcome
                == .missingCapability,
              "offline capability preview shows the projection-only image gap")
        check(hypotheticalPlans[1].first { $0.route == .bleImage }?.outcome == .authorized,
              "offline capability preview shows the full image capability")

        // MARK: Legacy mixed JPEG writes, 501 cap and tail-ACK timing

        check(NiuBLEProjectionFraming.payloadBudget(mtu: 512, protocolVersion: 20) == 501,
              "legacy framing caps 512 ATT MTU at 501 payload bytes")
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 517, protocolVersion: 20) == 501,
              "legacy framing caps 517 ATT MTU at 501 payload bytes")
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 185, protocolVersion: 20) == 174,
              "legacy framing keeps the smaller 185 ATT MTU budget")
        check(NiuBLEProjectionFraming.payloadBudget(mtu: 512, protocolVersion: 21) == 494,
              "v21 framing is unchanged by the legacy cap")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 512,
                                                           protocolVersion: 20) == 496,
              "adaptive legacy profile keeps its conservative 16-byte deduction")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 517,
                                                           protocolVersion: 20) == 501,
              "adaptive legacy profile reaches the 501 cap at 517")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 185,
                                                           protocolVersion: 20) == 169,
              "adaptive legacy profile stays below 174 at 185")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 512,
                                                           protocolVersion: 20,
                                                           userLimit: 100) == 100,
              "a positive user payload cap still wins")
        check(NiuAdaptiveNavigationImageProfile.usableBytes(mtuSize: 512,
                                                           protocolVersion: 30) == nil,
              "unsupported protocol still fails closed")

        // An explicit task budget is never applied twice, but still yields to
        // the physical ATT framing cap and observed with-response write length.
        let explicitPeer = MockPeer(mtu: 100, protocolVersion: 21)
        let explicitSender = try! NiuBLEProjectionSender(
            transport: explicitPeer,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2,
                                                         explicitPayloadBudget: 200))
        try! explicitSender.begin(fileData: syntheticPayload(count: 500),
                                  width: 345, height: 255, speedKmh: nil, now: 0)
        check(explicitSender.lastTransferDescriptor?.payloadBudget == 82,
              "explicit budget stays capped by v21 framing at ATT MTU 100")
        explicitSender.cancel()

        let observedChannel = MockMixedChannel()
        observedChannel.protocolVersion = 21
        observedChannel.mtu = 517
        observedChannel.maximumWriteLength = 500
        observedChannel.supportsWriteWithoutResponse = false
        observedChannel.maximumWriteLengthWithoutResponse = 0
        let observedTransport = NiuBLEProjectionNavigationTransport(channel: observedChannel, timeout: 2)
        let observedSender = try! NiuBLEProjectionSender(
            transport: observedTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2,
                                                         explicitPayloadBudget: 494))
        try! observedSender.begin(fileData: syntheticPayload(count: 1200),
                                  width: 345, height: 255, speedKmh: nil, now: 0)
        check(observedSender.lastTransferDescriptor?.payloadBudget == 485,
              "observed GATT write limit subtracts v21 framing even with explicit task budget")
        observedSender.cancel()

        let mixedChannel = MockMixedChannel()
        let mixedNow: TimeInterval = 0
        let mixedTransport = NiuBLEProjectionNavigationTransport(channel: mixedChannel,
                                                                 timeout: 2,
                                                                 now: { mixedNow })
        let mixedSender = try! NiuBLEProjectionSender(
            transport: mixedTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        let mixedPayload = syntheticPayload(count: 6468)
        try! mixedSender.begin(fileData: mixedPayload,
                               width: 345,
                               height: 255,
                               speedKmh: nil,
                               now: 0)
        check(mixedSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 0),
              "6468 bytes / 501 builds 13 chunks and waits for index 12")
        check(mixedSender.lastTransferDescriptor?.payloadBudget == 501,
              "mixed transfer reports the 501 payload budget")
        let dataWrites = Array(mixedChannel.writes.dropFirst(2))
        check(dataWrites.map { $0.bytes }
                == Array(repeating: 509, count: 12) + [464],
              "write value lengths are 509 x12 then 464")
        check(dataWrites.map { $0.mode }
                == Array(repeating: NiuBLEProjectionWriteMode.unacknowledged, count: 12)
                    + [NiuBLEProjectionWriteMode.acknowledged],
              "12 interior chunks are unacknowledged and the final chunk is acknowledged")
        check(mixedChannel.writes.prefix(2).allSatisfy { $0.mode == .acknowledged },
              "transfer start and metadata stay acknowledged")
        check(!mixedChannel.encodedMessages.contains { message in
            if case .confirmRequest = message { return true }
            return false
        }, "mixed legacy sends no synthetic confirm frame")
        try! mixedSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: mixedTransport.sessionToken,
                                            confirmedThroughIndex: 12),
            now: 0.097
        )
        check(mixedSender.state == .completed,
              "a separate business ACK at +97 ms completes the transfer")
        check(mixedSender.confirmedThroughIndex == 12,
              "only the separate ACK advances the confirmed index")

        // Every group tail, not only the last chunk of the whole file, is
        // acknowledged. Two groups of three chunks: 2 no-response + 1 ack each.
        let groupChannel = MockMixedChannel()
        let groupTransport = NiuBLEProjectionNavigationTransport(channel: groupChannel, timeout: 2)
        let groupSender = try! NiuBLEProjectionSender(
            transport: groupTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 3,
                                                         acknowledgementTimeout: 0.2)
        )
        try! groupSender.begin(fileData: syntheticPayload(count: 3000),
                               width: 345,
                               height: 255,
                               speedKmh: nil,
                               now: 0)
        check(groupSender.state == .awaitingAcknowledgement(expectedIndex: 2, attempt: 0),
              "first group of three waits at its own tail")
        let firstGroupModes = groupChannel.writes.dropFirst(2).map { $0.mode }
        check(firstGroupModes == [.unacknowledged, .unacknowledged, .acknowledged],
              "group tail is acknowledged while interior chunks skip the response")
        try! groupSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: groupTransport.sessionToken,
                                            confirmedThroughIndex: 2),
            now: 0.01
        )
        check(groupSender.state == .awaitingAcknowledgement(expectedIndex: 5, attempt: 0),
              "second group waits at its own tail")
        let allGroupModes = groupChannel.writes.dropFirst(2).map { $0.mode }
        check(Array(allGroupModes.suffix(3)) == [.unacknowledged,
                                                 .unacknowledged,
                                                 .acknowledged],
              "second group also acknowledges only its tail plus retransmissions")
        try! groupSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: groupTransport.sessionToken,
                                            confirmedThroughIndex: 5),
            now: 0.02
        )
        check(groupSender.state == .completed, "multi-group mixed transfer completes")
        check(!groupChannel.encodedMessages.contains { message in
            if case .confirmRequest = message { return true }
            return false
        }, "multi-group mixed transfer has no synthetic confirm frames")

        // Mode dispatch must go through the protocol witness table, not an
        // extension default that would silently fall back to acknowledged.
        let protocolChannel = MockMixedChannel()
        let protocolTyped: NiuBLEProjectionNavigationChannel = protocolChannel
        var protocolWriteResult: Result<Void, Error>?
        protocolTyped.writeNavigationFrame(Data([0x01]),
                                           mode: .unacknowledged) { result in
            protocolWriteResult = result
        }
        check(protocolChannel.writes.last?.mode == .unacknowledged
                && protocolWriteResult != nil,
              "protocol-typed channel applies the requested write mode")

        // A retried group is conservatively re-sent with acknowledged writes.
        let retransmitChannel = MockMixedChannel()
        let retransmitTransport = NiuBLEProjectionNavigationTransport(channel: retransmitChannel,
                                                                      timeout: 2,
                                                                      now: { 0 })
        let retransmitSender = try! NiuBLEProjectionSender(
            transport: retransmitTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! retransmitSender.begin(fileData: syntheticPayload(count: 1500),
                                    width: 345,
                                    height: 255,
                                    speedKmh: nil,
                                    now: 0)
        _ = retransmitSender.tick(now: 0.3)
        let retransmittedWrites = Array(retransmitChannel.writes.dropFirst(5))
        check(retransmittedWrites.count == 3
                && retransmittedWrites.allSatisfy { $0.mode == .acknowledged },
              "retransmitted interior chunks use acknowledged writes")
        check(!retransmitChannel.encodedMessages.contains { message in
            if case .confirmRequest = message { return true }
            return false
        }, "mixed retry sends no synthetic confirm frame")

        // The acknowledgement window opens after the tail write completes, not
        // when the tail frame is enqueued behind the group.
        let tailChannel = MockMixedChannel()
        tailChannel.autoComplete = false
        var tailNow: TimeInterval = 0
        let tailTransport = NiuBLEProjectionNavigationTransport(channel: tailChannel,
                                                                timeout: 2,
                                                                now: { tailNow })
        let tailSender = try! NiuBLEProjectionSender(
            transport: tailTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 1.0)
        )
        try! tailSender.begin(fileData: syntheticPayload(count: 1002),
                              width: 345,
                              height: 255,
                              speedKmh: nil,
                              now: 0)
        check(tailTransport.pendingWriteCount == 3 && tailChannel.completions.count == 1,
              "three frames remain queued while transfer start is the one active write")
        _ = tailSender.tick(now: 0.5)
        check(tailSender.state == .awaitingAcknowledgement(expectedIndex: 1, attempt: 0),
              "no ACK timeout while the tail write is still queued")
        tailNow = 0.6
        while !tailChannel.completions.isEmpty {
            tailChannel.finishNext(.success(()))
        }
        _ = tailSender.tick(now: 0.65)
        check(tailSender.state == .awaitingAcknowledgement(expectedIndex: 1, attempt: 0),
              "timeout window starts at tail-write completion")
        _ = tailSender.tick(now: 1.7)
        if case .awaitingAcknowledgement(_, let attempt) = tailSender.state {
            check(attempt == 1, "timeout retries only after the completed tail window")
        } else {
            check(false, "tail-timed sender remains awaiting a retried group")
        }

        // An early valid ACK is accepted; late write completions cannot complete
        // or corrupt the already-finished transfer.
        let earlyChannel = MockMixedChannel()
        earlyChannel.autoComplete = false
        let earlyTransport = NiuBLEProjectionNavigationTransport(channel: earlyChannel, timeout: 2)
        let earlySender = try! NiuBLEProjectionSender(
            transport: earlyTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! earlySender.begin(fileData: syntheticPayload(count: 6468),
                               width: 345,
                               height: 255,
                               speedKmh: nil,
                               now: 0)
        // Too early: the metadata/interior writes are still ahead of the tail.
        try! earlySender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: earlyTransport.sessionToken,
                                            confirmedThroughIndex: 12),
            now: 0.05
        )
        check(earlySender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 0),
              "too-early ACK is ignored before the tail is in flight")
        while !earlyTransport.isAcknowledgedTailInFlight(expectedIndex: 12) {
            earlyChannel.finishNext(.success(()))
        }
        check(earlyChannel.completions.count == 1,
              "only the acknowledged tail remains in flight")
        try! earlySender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: earlyTransport.sessionToken,
                                            confirmedThroughIndex: 12),
            now: 0.1
        )
        check(earlySender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 0),
              "in-flight tail ACK is buffered without completing early")
        earlyChannel.finishNext(.success(()))
        check(earlySender.state == .completed,
              "buffered ACK applies only after the tail callback")

        // A tail write completion that never arrives is bounded.
        let missingTailChannel = MockMixedChannel()
        missingTailChannel.autoComplete = false
        let missingTailTransport = NiuBLEProjectionNavigationTransport(channel: missingTailChannel,
                                                                       timeout: 2)
        let missingTailSender = try! NiuBLEProjectionSender(
            transport: missingTailTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.1)
        )
        try! missingTailSender.begin(fileData: syntheticPayload(count: 1002),
                                     width: 345,
                                     height: 255,
                                     speedKmh: nil,
                                     now: 0)
        _ = missingTailSender.tick(now: 0.2)
        if case .failed(.acknowledgementTimeout(let attempts)) = missingTailSender.state {
            check(attempts == 1, "missing tail completion fails within the bound")
        } else {
            check(false, "missing tail completion must not hang")
        }

        // A channel without write-without-response keeps all data acknowledged.
        let fallbackChannel = MockMixedChannel()
        fallbackChannel.supportsWriteWithoutResponse = false
        fallbackChannel.maximumWriteLengthWithoutResponse = 0
        let fallbackTransport = NiuBLEProjectionNavigationTransport(channel: fallbackChannel,
                                                                    timeout: 2)
        let fallbackSender = try! NiuBLEProjectionSender(
            transport: fallbackTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! fallbackSender.begin(fileData: syntheticPayload(count: 1002),
                                  width: 345,
                                  height: 255,
                                  speedKmh: nil,
                                  now: 0)
        check(fallbackChannel.writes.dropFirst(2).allSatisfy { $0.mode == .acknowledged },
              "unsupported mixed writes fall back to acknowledged data chunks")

        // A frame larger than the without-response write limit also falls back.
        let sizeFallbackChannel = MockMixedChannel()
        sizeFallbackChannel.maximumWriteLengthWithoutResponse = 100
        let sizeFallbackTransport = NiuBLEProjectionNavigationTransport(channel: sizeFallbackChannel,
                                                                        timeout: 2)
        let sizeFallbackSender = try! NiuBLEProjectionSender(
            transport: sizeFallbackTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! sizeFallbackSender.begin(fileData: syntheticPayload(count: 1002),
                                      width: 345,
                                      height: 255,
                                      speedKmh: nil,
                                      now: 0)
        check(sizeFallbackChannel.writes.dropFirst(2).allSatisfy { $0.mode == .acknowledged },
              "oversized unacknowledged frames fall back to acknowledged writes")

        // Protocol 2.1 keeps the fully acknowledged legacy behavior.
        let v21Channel = MockMixedChannel()
        v21Channel.protocolVersion = 21
        let v21Transport = NiuBLEProjectionNavigationTransport(channel: v21Channel, timeout: 2)
        let v21Sender = try! NiuBLEProjectionSender(
            transport: v21Transport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! v21Sender.begin(fileData: syntheticPayload(count: 1002),
                             width: 345,
                             height: 255,
                             speedKmh: nil,
                             now: 0)
        let v21ChunkCount = Int(v21Sender.lastTransferDescriptor?.chunkCount ?? 0)
        let v21DataModes = Array(v21Channel.writes.dropFirst(2).map { $0.mode })
        check(v21ChunkCount == 3 && v21DataModes.count == v21ChunkCount + 1 &&
                v21DataModes.prefix(v21ChunkCount - 1).allSatisfy { $0 == .unacknowledged } &&
                v21DataModes[v21ChunkCount - 1] == .acknowledged &&
                v21DataModes.dropFirst(v21ChunkCount).allSatisfy { $0 == .acknowledged },
              "protocol 2.1 uses unacknowledged interior chunks while final chunk and confirm stay acknowledged")

        // A single final chunk requests a response.
        let singleChannel = MockMixedChannel()
        let singleTransport = NiuBLEProjectionNavigationTransport(channel: singleChannel, timeout: 2)
        let singleSender = try! NiuBLEProjectionSender(
            transport: singleTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! singleSender.begin(fileData: syntheticPayload(count: 400),
                                width: 345,
                                height: 255,
                                speedKmh: nil,
                                now: 0)
        check(singleSender.state == .awaitingAcknowledgement(expectedIndex: 0, attempt: 0),
              "a single partial chunk forms one group")
        let singleDataWrites = Array(singleChannel.writes.dropFirst(2))
        check(singleDataWrites.count == 1
                && singleDataWrites[0].bytes == 408
                && singleDataWrites[0].mode == .acknowledged,
              "the single final data chunk requests a response")
        // The acknowledged link write completion cannot substitute for the
        // business ACK, and a later duplicate ACK cannot reopen/fail it.
        try! singleSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: singleTransport.sessionToken,
                                            confirmedThroughIndex: 0),
            now: 0.01)
        check(singleSender.state == .completed && singleSender.confirmedThroughIndex == 0,
              "single chunk completes only after its business ACK")
        try! singleSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: singleTransport.sessionToken,
                                            confirmedThroughIndex: 0),
            now: 0.02)
        check(singleSender.state == .completed,
              "duplicate late single-chunk ACK keeps the completed result")
        try! singleSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: singleTransport.sessionToken,
                                                  index: 0),
            now: 0.03)
        check(singleSender.state == .completed,
              "pointless late chunk retry reply cannot change a completed single chunk")

        // Cancellation and invalidation fail closed without a completion.
        let cancelChannel = MockMixedChannel()
        cancelChannel.autoComplete = false
        let cancelTransport = NiuBLEProjectionNavigationTransport(channel: cancelChannel, timeout: 2)
        let cancelSender = try! NiuBLEProjectionSender(
            transport: cancelTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! cancelSender.begin(fileData: syntheticPayload(count: 1002),
                                width: 345,
                                height: 255,
                                speedKmh: nil,
                                now: 0)
        cancelTransport.invalidate()
        _ = cancelSender.tick(now: 0.1)
        check(cancelSender.state == .failed(.disconnected),
              "cancellation cannot leave the sender awaiting an ACK")
        check(cancelTransport.state == .closed,
              "cancelled navigation transport closes")

        // A wrong index and a stale session still fail closed on the mixed path.
        let mixedStaleChannel = MockMixedChannel()
        let mixedStaleTransport = NiuBLEProjectionNavigationTransport(channel: mixedStaleChannel,
                                                                      timeout: 2)
        let mixedStaleSender = try! NiuBLEProjectionSender(
            transport: mixedStaleTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! mixedStaleSender.begin(fileData: syntheticPayload(count: 6468),
                                    width: 345,
                                    height: 255,
                                    speedKmh: nil,
                                    now: 0)
        do {
            try mixedStaleSender.receive(
                NiuBLEProjectionAcknowledgement(sessionToken: mixedStaleTransport.sessionToken &+ 1,
                                                confirmedThroughIndex: 12),
                now: 0.05
            )
            check(false, "mixed stale session ACK rejected")
        } catch let error as NiuBLEProjectionError {
            check(error == .sessionMismatch(expected: mixedStaleTransport.sessionToken,
                                            received: mixedStaleTransport.sessionToken &+ 1),
                  "mixed stale session ACK rejected")
        } catch {
            check(false, "mixed stale session ACK unexpected error")
        }
        check(mixedStaleSender.state != .completed,
              "a stale session ACK cannot complete the transfer")

        // MARK: Legacy mixed selective loss recovery (command 05 per missing index)

        check(!mixedTransport.supportsSelectiveRetransmit,
              "existing non-opt-in mixed transport keeps the legacy behavior")

        let selectivePayload = syntheticPayload(count: 6468)
        let selectiveChunk4 = selectivePayload.subdata(in: 4 * 501..<5 * 501)
        let selectiveChunk8 = selectivePayload.subdata(in: 8 * 501..<9 * 501)
        let selectiveChannel = MockMixedChannel()
        selectiveChannel.supportsSelectiveRetransmit = true
        var selectiveNow: TimeInterval = 0
        let selectiveTransport = NiuBLEProjectionNavigationTransport(channel: selectiveChannel,
                                                                     timeout: 2,
                                                                     now: { selectiveNow })
        check(selectiveTransport.supportsSelectiveRetransmit,
              "opt-in legacy mixed transport advertises selective retransmit")
        let selectiveSender = try! NiuBLEProjectionSender(
            transport: selectiveTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! selectiveSender.begin(fileData: selectivePayload,
                                   width: 345,
                                   height: 255,
                                   speedKmh: nil,
                                   now: 0)
        check(selectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 0),
              "selective setup starts with the normal 04 tail group")
        check(selectiveChannel.writes.count == 15,
              "selective setup keeps the normal start, metadata and 13 data writes")
        let selectiveWritesBefore = selectiveChannel.writes.count
        try! selectiveSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: selectiveTransport.sessionToken,
                                                 index: 4),
            now: 0.01
        )
        check(selectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 0)
                && selectiveChannel.writes.count == selectiveWritesBefore,
              "a 05 acknowledgement outside a retry window is ignored")
        try! selectiveSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: selectiveTransport.sessionToken,
                                            confirmedThroughIndex: 12,
                                            missingIndices: [4, 8]),
            now: 0.05
        )
        check(selectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 1),
              "original group tail is kept while selective retries run")
        check(selectiveChannel.selectiveChunks.count == 1
                && selectiveChannel.selectiveChunks[0].index == 4
                && selectiveChannel.selectiveChunks[0].payload == selectiveChunk4,
              "only the first missing original chunk is sent")
        check(selectiveChannel.writes.count == selectiveWritesBefore + 1
                && selectiveChannel.writes.last?.mode == .acknowledged,
              "the first selective chunk is one acknowledged write")
        let expectedChunk4Frame = legacyChunkFrame(command: 0x05, index: 4, payload: selectiveChunk4)
        check(selectiveChannel.writtenFrames.last == expectedChunk4Frame
                && expectedChunk4Frame.first == 0x05,
              "the first retransmit uses exact legacy command 05 framing")
        check(selectiveSender.confirmedThroughIndex == nil,
              "a missing reply keeps the original group unconfirmed")
        try! selectiveSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: selectiveTransport.sessionToken,
                                                 index: 8),
            now: 0.06
        )
        check(selectiveChannel.selectiveChunks.count == 1
                && selectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 1),
              "a wrong 05 index cannot advance to the next missing chunk")
        try! selectiveSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: selectiveTransport.sessionToken,
                                            confirmedThroughIndex: 12),
            now: 0.07
        )
        check(selectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 1)
                && selectiveSender.confirmedThroughIndex == nil
                && selectiveChannel.selectiveChunks.count == 1,
              "a stale 04 reply is ignored during selective retry")
        try! selectiveSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: selectiveTransport.sessionToken,
                                                 index: 4),
            now: 0.08
        )
        check(selectiveChannel.selectiveChunks.count == 2
                && selectiveChannel.selectiveChunks[1].index == 8
                && selectiveChannel.selectiveChunks[1].payload == selectiveChunk8,
              "the second listed missing chunk is sent only after the first 05 reply")
        check(selectiveChannel.writes.count == selectiveWritesBefore + 2
                && selectiveChannel.writes.last?.mode == .acknowledged,
              "the second selective chunk is one acknowledged write")
        let expectedChunk8Frame = legacyChunkFrame(command: 0x05, index: 8, payload: selectiveChunk8)
        check(selectiveChannel.writtenFrames.last == expectedChunk8Frame,
              "the second retransmit uses exact legacy command 05 framing")
        check(selectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 1)
                && selectiveSender.confirmedThroughIndex == nil,
              "the original group stays unconfirmed until every missing index confirms")
        try! selectiveSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: selectiveTransport.sessionToken,
                                                 index: 8),
            now: 0.09
        )
        check(selectiveSender.state == .completed
                && selectiveSender.confirmedThroughIndex == 12,
              "the original group completes after all requested 05 confirmations")
        check(selectiveChannel.writes.count == selectiveWritesBefore + 2,
              "selective retries add no extra tail transmission or final 04")
        check(selectiveChannel.selectiveChunks.map { $0.index } == [4, 8],
              "missing indices are processed in their original listed order")
        check(Array(selectiveChannel.writtenFrames.suffix(2))
                == [expectedChunk4Frame, expectedChunk8Frame],
              "only the two command-05 retransmits were appended after the original tail")
        try! selectiveSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: selectiveTransport.sessionToken,
                                                 index: 4),
            now: 0.10
        )
        check(selectiveSender.state == .completed,
              "a late 05 confirmation cannot change a completed transfer")

        // A non-final original group advances only after the selective example
        // confirms, using the original groupEnd and then the normal next group.
        let multiGroupChannel = MockMixedChannel()
        multiGroupChannel.supportsSelectiveRetransmit = true
        let multiGroupTransport = NiuBLEProjectionNavigationTransport(channel: multiGroupChannel,
                                                                      timeout: 2)
        let multiGroupSender = try! NiuBLEProjectionSender(
            transport: multiGroupTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 3,
                                                         acknowledgementTimeout: 0.2)
        )
        try! multiGroupSender.begin(fileData: syntheticPayload(count: 3000),
                                    width: 345,
                                    height: 255,
                                    speedKmh: nil,
                                    now: 0)
        let multiGroupWritesBefore = multiGroupChannel.writes.count
        try! multiGroupSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: multiGroupTransport.sessionToken,
                                            confirmedThroughIndex: 2,
                                            missingIndices: [1]),
            now: 0.05
        )
        check(multiGroupChannel.selectiveChunks.count == 1
                && multiGroupChannel.selectiveChunks[0].index == 1
                && multiGroupSender.state == .awaitingAcknowledgement(expectedIndex: 2,
                                                                      attempt: 1),
              "first non-final group keeps its original tail while retrying")
        try! multiGroupSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: multiGroupTransport.sessionToken,
                                                 index: 1),
            now: 0.06
        )
        check(multiGroupSender.confirmedThroughIndex == 2
                && multiGroupSender.state == .awaitingAcknowledgement(expectedIndex: 5,
                                                                      attempt: 0),
              "confirmed selective retry completes the original group and starts the next")
        check(multiGroupChannel.writes.count == multiGroupWritesBefore + 1 + 3,
              "only the retry plus the next normal group are written")
        check(!multiGroupChannel.encodedMessages.contains { message in
            if case .confirmRequest = message { return true }
            return false
        }, "selective retry keeps the mixed no-synthetic-confirm flow")

        // Early valid 05 reply during the in-flight link write is buffered until
        // that write completes; link completion alone never progresses.
        let earlySelectiveChannel = MockMixedChannel()
        earlySelectiveChannel.supportsSelectiveRetransmit = true
        var earlySelectiveNow: TimeInterval = 0
        let earlySelectiveTransport = NiuBLEProjectionNavigationTransport(
            channel: earlySelectiveChannel,
            timeout: 2,
            now: { earlySelectiveNow }
        )
        let earlySelectiveSender = try! NiuBLEProjectionSender(
            transport: earlySelectiveTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! earlySelectiveSender.begin(fileData: selectivePayload,
                                        width: 345,
                                        height: 255,
                                        speedKmh: nil,
                                        now: 0)
        earlySelectiveChannel.autoComplete = false
        try! earlySelectiveSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: earlySelectiveTransport.sessionToken,
                                            confirmedThroughIndex: 12,
                                            missingIndices: [4, 8]),
            now: 0.10
        )
        check(earlySelectiveChannel.selectiveChunks.count == 1
                && earlySelectiveChannel.completions.count == 1,
              "command 05 waits for its acknowledged link write completion")
        try! earlySelectiveSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: earlySelectiveTransport.sessionToken,
                                                 index: 4),
            now: 0.11
        )
        check(earlySelectiveChannel.selectiveChunks.count == 1
                && earlySelectiveSender.confirmedThroughIndex == nil
                && earlySelectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12,
                                                                          attempt: 1),
              "an early 05 reply is buffered while its link write is in flight")
        earlySelectiveNow = 0.12
        earlySelectiveChannel.finishNext(.success(()))
        check(earlySelectiveChannel.selectiveChunks.count == 2
                && earlySelectiveChannel.selectiveChunks[1].index == 8,
              "the buffered 05 reply advances only after link write completion")
        check(earlySelectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 1)
                && earlySelectiveSender.confirmedThroughIndex == nil,
              "link completion never completes the original group early")
        check(earlySelectiveChannel.completions.count == 1,
              "the next command 05 also waits for its own link completion")
        earlySelectiveNow = 0.13
        earlySelectiveChannel.finishNext(.success(()))
        check(earlySelectiveSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 1),
              "link completion alone does not substitute for the 05 business reply")
        try! earlySelectiveSender.receiveChunkAcknowledgement(
            NiuBLEProjectionChunkAcknowledgement(sessionToken: earlySelectiveTransport.sessionToken,
                                                 index: 8),
            now: 0.14
        )
        check(earlySelectiveSender.state == .completed
                && earlySelectiveSender.confirmedThroughIndex == 12,
              "buffered early 05 and final 05 both confirm separately")

        // A channel that tries to return command 04 for a retry fails closed and
        // never writes that frame.
        let badSelectiveChannel = MockMixedChannel()
        badSelectiveChannel.supportsSelectiveRetransmit = true
        badSelectiveChannel.selectiveEncodeOverride = { index, payload in
            legacyChunkFrame(command: 0x04, index: index, payload: payload)
        }
        let badSelectiveTransport = NiuBLEProjectionNavigationTransport(channel: badSelectiveChannel,
                                                                        timeout: 2)
        let badSelectiveSender = try! NiuBLEProjectionSender(
            transport: badSelectiveTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! badSelectiveSender.begin(fileData: selectivePayload,
                                      width: 345,
                                      height: 255,
                                      speedKmh: nil,
                                      now: 0)
        let badSelectiveWritesBefore = badSelectiveChannel.writes.count
        do {
            try badSelectiveSender.receive(
                NiuBLEProjectionAcknowledgement(sessionToken: badSelectiveTransport.sessionToken,
                                                confirmedThroughIndex: 12,
                                                missingIndices: [4]),
                now: 0.05
            )
            check(false, "a 04 frame returned for selective retry is rejected")
        } catch {
            check(badSelectiveSender.state == .failed(.transportFailure),
                  "a 04 frame returned for selective retry fails closed")
        }
        check(badSelectiveChannel.writes.count == badSelectiveWritesBefore
                && badSelectiveChannel.selectiveChunks.count == 1,
              "no command 04 is silently written as a selective retry")

        // Bounded timeout while the acknowledged 05 write never completes.
        let writeWaitChannel = MockMixedChannel()
        writeWaitChannel.supportsSelectiveRetransmit = true
        var writeWaitNow: TimeInterval = 0
        let writeWaitTransport = NiuBLEProjectionNavigationTransport(channel: writeWaitChannel,
                                                                     timeout: 2,
                                                                     now: { writeWaitNow })
        let writeWaitSender = try! NiuBLEProjectionSender(
            transport: writeWaitTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! writeWaitSender.begin(fileData: selectivePayload,
                                   width: 345,
                                   height: 255,
                                   speedKmh: nil,
                                   now: 0)
        writeWaitChannel.autoComplete = false
        try! writeWaitSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: writeWaitTransport.sessionToken,
                                            confirmedThroughIndex: 12,
                                            missingIndices: [4]),
            now: 0.10
        )
        _ = writeWaitSender.tick(now: 0.15)
        check(writeWaitSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 1),
              "selective retry waits inside the bounded write window")
        writeWaitNow = 0.35
        _ = writeWaitSender.tick(now: 0.35)
        if case .failed(.acknowledgementTimeout) = writeWaitSender.state {
            check(writeWaitChannel.selectiveChunks.count == 1,
                  "write-completion timeout does not send another chunk")
        } else {
            check(false, "missing 05 link completion must time out")
        }

        // Bounded timeout after the write completed but the business 05 reply
        // never arrives.
        let replyWaitChannel = MockMixedChannel()
        replyWaitChannel.supportsSelectiveRetransmit = true
        var replyWaitNow: TimeInterval = 0
        let replyWaitTransport = NiuBLEProjectionNavigationTransport(channel: replyWaitChannel,
                                                                     timeout: 2,
                                                                     now: { replyWaitNow })
        let replyWaitSender = try! NiuBLEProjectionSender(
            transport: replyWaitTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! replyWaitSender.begin(fileData: selectivePayload,
                                   width: 345,
                                   height: 255,
                                   speedKmh: nil,
                                   now: 0)
        try! replyWaitSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: replyWaitTransport.sessionToken,
                                            confirmedThroughIndex: 12,
                                            missingIndices: [4]),
            now: 0.10
        )
        _ = replyWaitSender.tick(now: 0.15)
        check(replyWaitSender.state == .awaitingAcknowledgement(expectedIndex: 12, attempt: 1),
              "write completion alone does not confirm a selective retry")
        replyWaitNow = 0.35
        _ = replyWaitSender.tick(now: 0.35)
        if case .failed(.acknowledgementTimeout) = replyWaitSender.state {
            check(replyWaitChannel.selectiveChunks.count == 1,
                  "missing 05 business reply times out without sending next chunk")
        } else {
            check(false, "missing 05 business reply must time out")
        }

        // Cancellation/invalidation during selective retry fails closed.
        let cancelSelectiveChannel = MockMixedChannel()
        cancelSelectiveChannel.supportsSelectiveRetransmit = true
        let cancelSelectiveTransport = NiuBLEProjectionNavigationTransport(
            channel: cancelSelectiveChannel,
            timeout: 2
        )
        let cancelSelectiveSender = try! NiuBLEProjectionSender(
            transport: cancelSelectiveTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! cancelSelectiveSender.begin(fileData: selectivePayload,
                                         width: 345,
                                         height: 255,
                                         speedKmh: nil,
                                         now: 0)
        cancelSelectiveChannel.autoComplete = false
        try! cancelSelectiveSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: cancelSelectiveTransport.sessionToken,
                                            confirmedThroughIndex: 12,
                                            missingIndices: [4, 8]),
            now: 0.10
        )
        cancelSelectiveTransport.invalidate()
        _ = cancelSelectiveSender.tick(now: 0.20)
        check(cancelSelectiveSender.state == .failed(.disconnected)
                && cancelSelectiveChannel.selectiveChunks.count == 1,
              "cancellation during selective retry cannot complete or send the next chunk")

        // Stale session token on a 05 confirmation fails closed.
        let staleSelectiveChannel = MockMixedChannel()
        staleSelectiveChannel.supportsSelectiveRetransmit = true
        let staleSelectiveTransport = NiuBLEProjectionNavigationTransport(
            channel: staleSelectiveChannel,
            timeout: 2
        )
        let staleSelectiveSender = try! NiuBLEProjectionSender(
            transport: staleSelectiveTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.2)
        )
        try! staleSelectiveSender.begin(fileData: selectivePayload,
                                        width: 345,
                                        height: 255,
                                        speedKmh: nil,
                                        now: 0)
        try! staleSelectiveSender.receive(
            NiuBLEProjectionAcknowledgement(sessionToken: staleSelectiveTransport.sessionToken,
                                            confirmedThroughIndex: 12,
                                            missingIndices: [4]),
            now: 0.05
        )
        do {
            try staleSelectiveSender.receiveChunkAcknowledgement(
                NiuBLEProjectionChunkAcknowledgement(sessionToken: staleSelectiveTransport.sessionToken &+ 1,
                                                     index: 4),
                now: 0.06
            )
            check(false, "stale session 05 confirmation is rejected")
        } catch let error as NiuBLEProjectionError {
            check(error == .sessionMismatch(expected: staleSelectiveTransport.sessionToken,
                                            received: staleSelectiveTransport.sessionToken &+ 1),
                  "stale session 05 confirmation reports session mismatch")
        } catch {
            check(false, "stale session 05 confirmation unexpected error")
        }
        check(staleSelectiveSender.state != .completed,
              "stale session 05 confirmation cannot complete the transfer")

        // Protocol 2.1 never opts into legacy selective retransmit.
        let v21SelectiveChannel = MockMixedChannel()
        v21SelectiveChannel.protocolVersion = 21
        v21SelectiveChannel.supportsSelectiveRetransmit = true
        let v21SelectiveTransport = NiuBLEProjectionNavigationTransport(channel: v21SelectiveChannel,
                                                                        timeout: 2)
        check(!v21SelectiveTransport.supportsSelectiveRetransmit,
              "v21 never enables legacy selective retransmit")

        // Replay the 29 observed legacy JPEG sizes at the 501 payload budget.
        let replaySizes = Array(repeating: 6468, count: 7)
            + [6463, 6474, 6463, 6472]
            + Array(repeating: 6492, count: 3)
            + Array(repeating: 6502, count: 15)
        let replayBudget = NiuBLEProjectionFraming.payloadBudget(mtu: 512, protocolVersion: 20)
        let replayChunks = replaySizes.reduce(0) {
            $0 + NiuBLEProjectionFraming.chunkCount(byteLength: $1, payloadBudget: replayBudget)
        }
        check(replaySizes.count == 29 && replayBudget == 501 && replayChunks == 377,
              "29-size legacy JPEG replay yields 377 chunks at 501")

        // MARK: Kqi authorized grant -> legacy control module handoff
        // Injected fakes only: no SDK, credentials, radio or vehicle.

        func legacyCheckedFrame(_ body: Data) -> Data {
            var frame = body
            var sum = 0
            for byte in body {
                sum = (sum + Int(byte)) & 0xFF
            }
            frame.append(UInt8(sum))
            return frame
        }

        func legacyControlReplyFrame(module: MockNavigationControlModule,
                                     child: UInt8) -> Data {
            var payload = Data(repeating: 0, count: 16)
            payload[0] = UInt8(module.targetID)
            payload[1] = child
            let protected = MockNavigationControlModule.toyProtect(payload)!
            return legacyCheckedFrame(Data([0x01, 0x8D, 0x00]) + protected)
        }

        func legacy04Ack(_ index: UInt16, missing: [UInt16] = []) -> Data {
            let inner = try! NiuBLEProjectionInnerAckCodec.encode(
                echoedIndex: UInt32(index),
                status: missing.isEmpty ? .success : .missing,
                missingIndices: missing
            )
            return legacyCheckedFrame(Data([0x04]) + inner)
        }

        func legacy05Ack(_ index: UInt16, field: Data? = nil) -> Data {
            var frame = Data([0x05])
            let value = UInt32(index)
            frame.append(UInt8(truncatingIfNeeded: value >> 24))
            frame.append(UInt8(truncatingIfNeeded: value >> 16))
            frame.append(UInt8(truncatingIfNeeded: value >> 8))
            frame.append(UInt8(truncatingIfNeeded: value))
            frame.append(field ?? Data(repeating: 0, count: 14))
            return legacyCheckedFrame(frame)
        }

        let handoffPeer = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let handoffContext = NiuLiveVehicleConnectionContext(peerIdentifier: handoffPeer,
                                                             connectionGeneration: 7,
                                                             protocolVersion: 20)
        let handoff = NiuBLEAuthorizedNavigationHandoff()

        // Absence: no module factory / factory returns nil -> no capability.
        check(handoff.resolve(context: handoffContext, moduleFactory: nil) == nil,
              "handoff without module factory stays authorization-only")
        var absentFactoryCalls = 0
        let absent = handoff.resolve(context: handoffContext, moduleFactory: { _ in
            absentFactoryCalls += 1
            return nil
        })
        check(absent == nil && absentFactoryCalls == 1 && handoff.provider == nil,
              "handoff absent module publishes no navigation capability")

        // Independently supplied resolver/source stays authoritative.
        let suppliedMarker = MockCapabilityMarker()
        var suppliedModuleCalls = 0
        let supplied = handoff.resolve(
            context: handoffContext,
            independentlySuppliedResolver: { _ in
                NiuLiveVehicleAuthorizedCapabilities(
                    capabilities: .bluetoothNavigation,
                    bluetoothNavigationSource: suppliedMarker)
            },
            moduleFactory: { _ in
                suppliedModuleCalls += 1
                return MockNavigationControlModule(context: handoffContext)
            }
        )
        check(supplied?.capabilities == NiuLiveAdapterCapabilitySet.bluetoothNavigation
                && (supplied?.bluetoothNavigationSource as? MockCapabilityMarker) === suppliedMarker
                && suppliedModuleCalls == 0
                && handoff.provider == nil,
              "independent resolver remains authoritative and skips module factory")
        var foreignFactoryCalls = 0
        let foreignResult = handoff.resolve(
            context: handoffContext,
            moduleFactory: { _ in
                foreignFactoryCalls += 1
                return MockNavigationControlModule(context: handoffContext)
            },
            hasForeignNavigationProvider: { true }
        )
        check(foreignResult == nil && foreignFactoryCalls == 0,
              "existing foreign navigation provider is never replaced")

        // Wrong peer/generation/protocol/MTU modules are rejected and cleaned once.
        let wrongPeerModule = MockNavigationControlModule(context: handoffContext)
        wrongPeerModule.peerUUID = UUID()
        check(handoff.resolve(context: handoffContext, moduleFactory: { _ in wrongPeerModule }) == nil
                && wrongPeerModule.cleanupCount == 1
                && handoff.provider == nil,
              "wrong peer module is rejected")
        let wrongGenerationModule = MockNavigationControlModule(context: handoffContext)
        wrongGenerationModule.connectionGeneration += 1
        check(handoff.resolve(context: handoffContext,
                              moduleFactory: { _ in wrongGenerationModule }) == nil
                && wrongGenerationModule.cleanupCount == 1,
              "wrong generation module is rejected")
        let wrongProtocolModule = MockNavigationControlModule(context: handoffContext)
        wrongProtocolModule.protocolVersion = 10
        check(handoff.resolve(context: handoffContext,
                              moduleFactory: { _ in wrongProtocolModule }) == nil
                && wrongProtocolModule.cleanupCount == 1,
              "wrong protocol module is rejected")
        let wrongMTUModule = MockNavigationControlModule(context: handoffContext, mtu: 0)
        check(handoff.resolve(context: handoffContext, moduleFactory: { _ in wrongMTUModule }) == nil
                && wrongMTUModule.cleanupCount == 1,
              "module without a real valid MTU is rejected")
        let notReadyModule = MockNavigationControlModule(context: handoffContext, isReady: false)
        check(handoff.resolve(context: handoffContext, moduleFactory: { _ in notReadyModule }) == nil
                && notReadyModule.cleanupCount == 1,
              "not-ready module is rejected")

        // Late/stale host binding after the factory returns publishes nothing.
        let lateHostModule = MockNavigationControlModule(context: handoffContext)
        var hostBindingCurrent = true
        let lateHostResult = handoff.resolve(
            context: handoffContext,
            moduleFactory: { _ in
                hostBindingCurrent = false
                return lateHostModule
            },
            hostBindingIsCurrent: { hostBindingCurrent }
        )
        check(lateHostResult == nil && lateHostModule.cleanupCount == 1 && handoff.provider == nil,
              "stale host binding after factory return is rejected")

        // Legitimate handoff: exact offered context and same-session binding.
        let handoffModule = MockNavigationControlModule(context: handoffContext)
        var offeredContexts: [NiuLiveVehicleConnectionContext] = []
        var legitimateFactoryCalls = 0
        let handoffResult = handoff.resolve(
            context: handoffContext,
            moduleFactory: { context in
                legitimateFactoryCalls += 1
                offeredContexts.append(context)
                return handoffModule
            }
        )
        check(offeredContexts == [handoffContext] && legitimateFactoryCalls == 1,
              "module factory receives the exact post-grant context once")
        check(handoffResult?.capabilities == NiuLiveAdapterCapabilitySet.bluetoothNavigation,
              "bound legacy module publishes the navigation capability")
        let moduleProvider = handoffResult!.bluetoothNavigationSource
            as! NiuBLEAuthorizedNavigationModuleProvider
        check(moduleProvider === handoff.provider && handoff.boundContext == handoffContext,
              "handoff binds the wrapper to the same session context")
        check(moduleProvider.isReady
                && moduleProvider.peerUUID == handoffContext.peerIdentifier
                && moduleProvider.connectionEpoch == Int(handoffContext.connectionGeneration)
                && moduleProvider.protocolVersion == handoffContext.protocolVersion
                && moduleProvider.mtu == handoffModule.mtu
                && moduleProvider.navigationTargetID == handoffModule.targetID
                && (moduleProvider is NiuBLEAuthorizedNavigationAckSource)
                && (moduleProvider is NiuBLEAuthorizedNavigationRetransmitAckSource),
              "wrapper exposes live binding, MTU, target and both ACK sources")
        _ = handoff.resolve(context: handoffContext,
                            moduleFactory: { _ in
                                legitimateFactoryCalls += 1
                                return handoffModule
                            })
        check(legitimateFactoryCalls == 1 && handoff.provider === moduleProvider,
              "repeated same-context resolution does not replace the bound provider")

        // Same-session sender + real transport: controls first, data gated until
        // both protected start and info replies confirm.
        let gatedChannel = MockGatedNavigationChannel()
        gatedChannel.connectionGeneration = UInt32(truncatingIfNeeded: handoffContext.connectionGeneration)
        gatedChannel.protocolVersion = handoffContext.protocolVersion
        gatedChannel.mtu = handoffModule.mtu
        gatedChannel.navigationControlGate = moduleProvider
        gatedChannel.provider = moduleProvider
        let gatedTransport = NiuBLEProjectionNavigationTransport(channel: gatedChannel, timeout: 2)
        let gatedSender = try! NiuBLEProjectionSender(
            transport: gatedTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.5)
        )
        try! gatedSender.begin(fileData: syntheticPayload(count: 1000),
                               width: 345,
                               height: 255,
                               speedKmh: nil,
                               now: 0)
        let gatedDescriptor = gatedSender.lastTransferDescriptor!
        let expectedLegacyStart = NiuBLEImageFrame.legacyStart(
            version: 20,
            target: handoffModule.targetID,
            chunkCount: Int(gatedDescriptor.chunkCount),
            checksum: UInt16(truncatingIfNeeded: gatedDescriptor.checksumValue),
            protect: MockNavigationControlModule.toyProtect
        )
        let expectedLegacyInfo = NiuBLEImageFrame.legacyInfo(
            version: 20,
            target: handoffModule.targetID,
            width: Int(gatedDescriptor.metadata.width),
            height: Int(gatedDescriptor.metadata.height),
            jpegLength: Int(gatedDescriptor.metadata.byteLength),
            protect: MockNavigationControlModule.toyProtect
        )
        check(gatedChannel.writtenFrames.count == 1
                && gatedChannel.writtenFrames[0] == expectedLegacyStart!
                && gatedTransport.pendingWriteCount > 0,
              "only protected transferStart is written; metadata/data stay queued")
        let handoffToken = gatedChannel.connectionGeneration
        let tailIndex = gatedDescriptor.chunkCount - 1
        let prematureAck = legacy04Ack(tailIndex)
        check(moduleProvider.parseNavigationAcknowledgement(prematureAck,
                                                            sessionToken: handoffToken) == nil,
              "data ACK is rejected before start and info confirmation")
        var unrelatedTelemetry = Data(repeating: 0x01, count: 20)
        unrelatedTelemetry[0] = 0x01
        unrelatedTelemetry[1] = 0xA2
        moduleProvider.receiveNavigationNotification(unrelatedTelemetry)
        check(moduleProvider.isReady
                && moduleProvider.controlState == NiuBLEAuthorizedNavigationModuleProvider.ControlState.awaitingStart
                && gatedChannel.writtenFrames.count == 1
                && gatedTransport.pendingWriteCount > 0,
              "unrelated 20-byte 01 telemetry while awaiting start neither invalidates nor advances")

        moduleProvider.receiveNavigationNotification(
            legacyControlReplyFrame(module: handoffModule, child: 0x01))
        check(gatedChannel.writtenFrames.count == 2
                && gatedChannel.writtenFrames[1] == expectedLegacyInfo!,
              "start confirmation releases only the protected info control")
        let infoBytes = [UInt8](gatedChannel.writtenFrames[1])
        let decodedInfoPayload = infoBytes.count == 20
            ? MockNavigationControlModule.toyProtect(Data(infoBytes[3..<19]))
            : nil
        let expectedInfoPayload = Data([UInt8(handoffModule.targetID), 0x02, 0x01, 0x01])
            + gatedDescriptor.metadata.encoded
        check(decodedInfoPayload == expectedInfoPayload,
              "protected info control payload matches canonical metadata format")
        moduleProvider.receiveNavigationNotification(unrelatedTelemetry)
        check(moduleProvider.isReady
                && moduleProvider.controlState == NiuBLEAuthorizedNavigationModuleProvider.ControlState.awaitingInfo
                && gatedChannel.writtenFrames.count == 2,
              "unrelated 20-byte 01 telemetry while awaiting info neither invalidates nor advances")
        moduleProvider.receiveNavigationNotification(
            legacyControlReplyFrame(module: handoffModule, child: 0x02))
        let legacyChunkCount = Int(gatedDescriptor.chunkCount)
        check(gatedChannel.writtenFrames.count == 2 + legacyChunkCount,
              "info confirmation releases the queued legacy image chunks")
        let writtenChunkFrames = Array(gatedChannel.writtenFrames.dropFirst(2))
        check(writtenChunkFrames.allSatisfy { $0.first == 0x04 }
                && writtenChunkFrames.allSatisfy { $0.count <= gatedChannel.maximumWriteLength },
              "queued image frames are legacy command-04 chunks within the write limit")

        // Strict legacy 04 / 05 distinction and missing-list parsing.
        let parsedAck = moduleProvider.parseNavigationAcknowledgement(
            legacy04Ack(tailIndex), sessionToken: handoffToken)
        check(parsedAck == NiuBLEProjectionAcknowledgement(sessionToken: handoffToken,
                                                           confirmedThroughIndex: tailIndex),
              "legacy 04 success reply parses as a normal group ACK")
        let handoffMissingAck = moduleProvider.parseNavigationAcknowledgement(
            legacy04Ack(tailIndex, missing: [0]), sessionToken: handoffToken)
        check(handoffMissingAck?.confirmedThroughIndex == tailIndex
                && handoffMissingAck?.missingIndices == [0],
              "legacy 04 missing list parses into the semantic ACK")
        check(moduleProvider.parseNavigationRetransmitAcknowledgement(
                legacy04Ack(tailIndex), sessionToken: handoffToken) == nil,
              "legacy 04 is never accepted as a command-05 retransmit receipt")
        let legacy05 = legacy05Ack(0)
        check(moduleProvider.parseNavigationAcknowledgement(
                legacy05, sessionToken: handoffToken) == nil,
              "legacy 05 is never accepted as a normal command-04 group ACK")
        check(moduleProvider.parseNavigationRetransmitAcknowledgement(
                legacy05, sessionToken: handoffToken)
                == NiuBLEProjectionChunkAcknowledgement(sessionToken: handoffToken, index: 0),
              "legacy 05 clean receipt parses as a distinct chunk acknowledgement")
        var nonZero05 = Data(repeating: 0, count: 14)
        nonZero05[0] = 0x01
        let bad05 = legacy05Ack(0, field: nonZero05)
        check(moduleProvider.parseNavigationRetransmitAcknowledgement(
                bad05, sessionToken: handoffToken) == nil
                && moduleProvider.parseNavigationAcknowledgement(
                    bad05, sessionToken: handoffToken) == nil,
              "legacy 05 with a nonzero status field never confirms")
        check(moduleProvider.parseNavigationAcknowledgement(
                legacy04Ack(tailIndex), sessionToken: handoffToken &+ 1) == nil
                && moduleProvider.parseNavigationRetransmitAcknowledgement(
                    legacy05, sessionToken: handoffToken &+ 1) == nil,
              "both legacy ACK parsers reject a stale session token")
        try! gatedSender.receive(parsedAck!, now: 0.1)
        check(gatedSender.state == .completed,
              "validated legacy 04 completes the gated image transfer")

        for timeout in [true, false] {
            var time = 0.0
            let startup = NiuPhotoStartup(clock: { time })
            let m = MockNavigationControlModule(context: handoffContext)
            m.baudPreparation = .required
            m.autoRead = false
            func poll() -> String? { startup.blocked(m, request: true) }
            check(poll() != nil && m.probes.count == 1, "check initial status")
            m.probes.first?.complete(connection: 0, flags: 0)
            check(poll() != nil && m.steps.isEmpty, "ignore stale probe")
            m.probes.first?.complete(connection: m.connectionGeneration, flags: 0)
            check(poll() != nil && m.steps == ["baud"], "switch requested once")
            m.baudReplyTimedOut = timeout
            m.baudPreparation = timeout ? .failed : .ready
            check(poll() != nil, "a write is not a status read")
            time = timeout ? 1.19 : 1.99
            check(poll() != nil && m.probes.count == 1, "respect readback delay")
            time = timeout ? 1.2 : 2.0
            check(poll() != nil && m.probes.count == 2, "fresh read required")
            m.probes.last?.complete(connection: 0, flags: 1 << 30)
            check(poll() != nil, "wrong connection cannot confirm")
            m.probes.last?.complete(connection: m.connectionGeneration, flags: 1 << 30)
            check(poll() == nil && m.steps == ["baud"], "status confirmed")
        }
        do {
            var time = 0.0
            let startup = NiuPhotoStartup(clock: { time })
            let m = MockNavigationControlModule(context: handoffContext)
            m.baudPreparation = .required
            m.autoRead = false
            func poll() -> String? { startup.blocked(m, request: true) }
            check(poll() != nil, "baud timeout initial status read")
            m.probes.first?.complete(connection: m.connectionGeneration, flags: 0)
            check(poll() != nil && m.steps == ["baud"], "baud timeout requests switch once")
            m.baudReplyTimedOut = true
            m.baudPreparation = .failed
            check(poll() != nil, "timeout evidence waits before readback")
            time = 1.199
            check(poll() != nil && m.probes.count == 1, "timeout readback delay respected")
            time = 1.2
            check(poll() != nil && m.probes.count == 2, "first fresh verification read")
            m.probes.last?.complete(connection: m.connectionGeneration, flags: 0)
            check(poll() != nil && m.probes.count == 2, "still off schedules single bounded reread")
            time = 1.499
            check(poll() != nil && m.probes.count == 2, "reread delay respected")
            time = 1.5
            check(poll() != nil && m.probes.count == 3, "one fresh reread confirms original rate")
            m.probes.last?.complete(connection: m.connectionGeneration, flags: 0)
            check(poll() == nil && poll() == nil && m.steps == ["baud"] &&
                  m.probes.count == 3 && startup.baudNote.contains("回退原速"),
                  "confirmed original rate falls back without blind switch resend")
        }
        do {
            var time = 0.0
            let startup = NiuPhotoStartup(clock: { time })
            let m = MockNavigationControlModule(context: handoffContext)
            m.baudPreparation = .required
            m.autoRead = false
            func poll() -> String? { startup.blocked(m, request: true) }
            check(poll() != nil, "cancelled timeout initial read")
            m.probes.first?.complete(connection: m.connectionGeneration, flags: 0)
            check(poll() != nil, "cancelled timeout switch requested")
            m.baudReplyTimedOut = true
            m.baudPreparation = .failed
            check(poll() != nil, "cancelled timeout wait")
            time = 1.2
            check(poll() != nil && m.probes.count == 2, "cancelled timeout verification started")
            startup.cancelBaud()
            check(poll()?.contains("重新连接") == true && m.probes.count == 2,
                  "cancelled timeout stops with reconnect hint and no extra read")
            m.probes.last?.complete(connection: m.connectionGeneration, flags: 0)
            check(poll()?.contains("重新连接") == true && m.steps == ["baud"] &&
                  m.probes.count == 2,
                  "late timeout callback cannot write or extend retries")
        }
        for scenario in 0...2 {
            var time = 0.0
            let startup = NiuPhotoStartup(clock: { time })
            let m = MockNavigationControlModule(context: handoffContext)
            m.autoRead = false
            check(startup.blocked(m, request: true) == nil && m.probes.isEmpty, "unknown capability unchanged")
            m.baudPreparation = .required
            check(startup.blocked(m, request: true) != nil, "rate read started")
            m.probes.first?.complete(connection: m.connectionGeneration, flags: scenario == 0 ? 1 << 30 : 0)
            if scenario == 0 {
                check(startup.blocked(m, request: true) == nil && m.steps.isEmpty, "already enabled")
            } else {
                check(startup.blocked(m, request: true) != nil, "switch started")
                m.baudPreparation = .ready
                check(startup.blocked(m, request: true) != nil, "wait after ack")
                time = 2
                check(startup.blocked(m, request: true) != nil, "pending readback")
                if scenario == 2 { startup.cancelBaud() }
                m.probes.last?.complete(connection: m.connectionGeneration, flags: scenario == 2 ? 1 << 30 : 1)
                check(startup.blocked(m, request: true) != nil && !startup.waiting, "cancelled or still off")
            }
        }
        for hid in [true, false] {
            var time = 0.0
            let start = NiuPhotoStartup(clock: { time })
            let m = MockNavigationControlModule(context: handoffContext)
            m.hidBacklink = hid
            m.baudPreparation = .required
            m.navigationPreparation = .required
            for _ in 0..<2 { check(start.blocked(m, request: true) != nil, "wait for preparation") }
            check(m.steps == (hid ? ["nav"] : ["baud"]), "single preparation request per step")
            m.baudPreparation = .ready
            check(start.blocked(m, request: true) != nil, "wait for verification")
            time = 2.0
            check(start.blocked(m, request: true) != nil, "wait for navigation")
            check(m.probes.count == (hid ? 0 : 2), "HID bypass or two independent reads")
            m.navigationPreparation = .ready
            check(start.blocked(m, request: true) == nil, "both stages ready")
        }
        do {
            let m = MockNavigationControlModule(context: handoffContext)
            let startup = NiuPhotoStartup()
            m.baudPreparation = .pending
            check(startup.blocked(m, request: true) != nil && startup.waiting, "await speed")
            m.baudPreparation = .unknown
            check(startup.blocked(m, request: true) != nil && !startup.waiting, "lost speed confirmation")
            m.baudPreparation = .ready
            m.navigationPreparation = .pending
            check(startup.blocked(m, request: true) != nil && startup.waiting, "await navigation")
            m.navigationPreparation = .ready
            check(startup.blocked(m, request: true) == nil && !startup.waiting, "resume on confirmation")
        }
        for command in [UInt8(0xCD), UInt8(0x8D)] {
            let prefix = Data([0x5A, 0xA5, 0, 6, command, 0x12, 2, 6])
            var frame = legacyCheckedFrame(prefix)
            frame.append(0x96)
            check(NiuBLEImageFrame.controlFailure21(frame, target: 0x12, child: 2) != nil, "control error")
            check(NiuBLEImageFrame.reply(version: 21, target: 0x12, frame: frame, expectedSubtype: 2,
                                         expectedIndex: nil) == nil, "never release on negative status")
            check(NiuBLEImageFrame.controlFailure21(frame, target: 0x12, child: 1) == nil, "wrong phase")
            check(NiuBLEImageFrame.controlFailure21(frame, target: 0x25, child: 2) == nil, "wrong target")
            frame[7] = 0
            check(NiuBLEImageFrame.controlFailure21(frame, target: 0x12, child: 2) == nil, "bad checksum")
        }
        for negative in [true, false] {
            let m = MockNavigationControlModule(context: handoffContext)
            let p = NiuBLEAuthorizedNavigationModuleProvider(context: handoffContext, module: m)
            _ = try? p.encodeNavigationMessage(.transferStart(gatedDescriptor))
            p.navigationWriteStarting(.transferStart(gatedDescriptor))
            var frame = legacyControlReplyFrame(module: m, child: 1)
            if negative {
                frame[1] = 0xCD
                frame = legacyCheckedFrame(Data(frame.prefix(19)))
            } else { m.statusCode = 1 }
            p.receiveNavigationNotification(frame)
            check(!p.isReady && m.cleanupCount == 1, "negative photo replies stop before metadata")
        }

        // Out-of-order and malformed control replies fail closed.
        let orderModule = MockNavigationControlModule(context: handoffContext)
        let orderProvider = NiuBLEAuthorizedNavigationModuleProvider(
            context: handoffContext, module: orderModule)
        _ = try? orderProvider.encodeNavigationMessage(.transferStart(gatedDescriptor))
        _ = try? orderProvider.encodeNavigationMessage(.metadata(gatedDescriptor.metadata))
        orderProvider.receiveNavigationNotification(
            legacyControlReplyFrame(module: orderModule, child: 0x01))
        check(orderProvider.controlState == .awaitingStart, "unsent start cannot be acknowledged")
        orderProvider.navigationWriteStarting(.transferStart(gatedDescriptor))
        orderProvider.receiveNavigationNotification(
            legacyControlReplyFrame(module: orderModule, child: 0x02))
        check(!orderProvider.isReady
                && orderModule.cleanupCount == 1
                && orderProvider.controlState == .invalidated,
              "out-of-order info reply before start fails closed and cleans up once")
        orderProvider.receiveNavigationNotification(
            legacyControlReplyFrame(module: orderModule, child: 0x01))
        check(orderProvider.controlState == .invalidated
                && orderProvider.parseNavigationAcknowledgement(
                    legacy04Ack(tailIndex), sessionToken: handoffToken) == nil,
              "late control/ACK callbacks after invalidation are ignored")

        let badReplyModule = MockNavigationControlModule(context: handoffContext)
        let badReplyProvider = NiuBLEAuthorizedNavigationModuleProvider(
            context: handoffContext, module: badReplyModule)
        _ = try? badReplyProvider.encodeNavigationMessage(.transferStart(gatedDescriptor))
        badReplyProvider.navigationWriteStarting(.transferStart(gatedDescriptor))
        var badReplyFrame = legacyControlReplyFrame(module: badReplyModule, child: 0x01)
        badReplyFrame[badReplyFrame.count - 1] = badReplyFrame[badReplyFrame.count - 1] &+ 1
        badReplyProvider.receiveNavigationNotification(badReplyFrame)
        check(!badReplyProvider.isReady && badReplyModule.cleanupCount == 1,
              "malformed legacy control reply fails closed")

        // Invalidation is idempotent and stale callbacks never revive it.
        handoff.invalidate()
        check(moduleProvider.isReady == false
                && handoff.provider == nil
                && handoff.boundContext == nil
                && handoffModule.cleanupCount == 1,
              "handoff invalidation detaches and cleans up the module once")
        handoff.invalidate()
        check(handoffModule.cleanupCount == 1,
              "repeated handoff invalidation does not double-clean the module")
        moduleProvider.receiveNavigationNotification(
            legacyControlReplyFrame(module: handoffModule, child: 0x01))
        check(!moduleProvider.isReady
                && moduleProvider.parseNavigationAcknowledgement(
                    legacy04Ack(tailIndex), sessionToken: handoffToken) == nil
                && moduleProvider.parseNavigationRetransmitAcknowledgement(
                    legacy05, sessionToken: handoffToken) == nil,
              "late callbacks after invalidation never recover the provider")

        // Replacement/wrong generation: old provider invalidated, late old
        // callbacks cannot affect the new session.
        let nextContext = NiuLiveVehicleConnectionContext(peerIdentifier: handoffPeer,
                                                          connectionGeneration: 8,
                                                          protocolVersion: 20)
        let firstReplacementModule = MockNavigationControlModule(context: handoffContext)
        _ = handoff.resolve(context: handoffContext,
                            moduleFactory: { _ in firstReplacementModule })
        let firstReplacementProvider = handoff.provider
        let nextModule = MockNavigationControlModule(context: nextContext)
        let nextResult = handoff.resolve(context: nextContext,
                                         moduleFactory: { _ in nextModule })
        let nextProvider = nextResult?.bluetoothNavigationSource
            as? NiuBLEAuthorizedNavigationModuleProvider
        check(firstReplacementModule.cleanupCount == 1
                && handoff.provider === nextProvider
                && nextProvider !== firstReplacementProvider
                && nextProvider?.isReady == true,
              "new context invalidates the previous provider and binds the new one")
        firstReplacementProvider?.receiveNavigationNotification(
            legacyControlReplyFrame(module: firstReplacementModule, child: 0x01))
        check(nextProvider?.controlState == NiuBLEAuthorizedNavigationModuleProvider.ControlState.idle
                && nextProvider?.parseNavigationAcknowledgement(
                    legacy04Ack(tailIndex), sessionToken: handoffToken) == nil,
              "late old-session callbacks do not touch the new binding")
        handoff.invalidate()
        check(nextModule.cleanupCount == 1,
              "new binding cleanup runs once on invalidation")

        // Live module drift after binding is rejected and gate invalidation stops
        // queued image data without another wire write.
        let driftModule = MockNavigationControlModule(context: handoffContext)
        let driftProvider = NiuBLEAuthorizedNavigationModuleProvider(
            context: handoffContext, module: driftModule)
        driftModule.connectionGeneration += 1
        check(!driftProvider.isReady && driftProvider.isNavigationControlGateInvalidated,
              "module context drift after binding invalidates the gate")
        check((try? driftProvider.encodeNavigationMessage(.transferStart(gatedDescriptor))) == nil,
              "drifting module refuses further semantic encoding")

        do {
            let deadlineModule = MockNavigationControlModule(context: handoffContext)
            let holder = NiuBLEAuthorizedNavigationHandoff()
            _ = holder.resolve(context: handoffContext, moduleFactory: { _ in deadlineModule })
            let provider = holder.provider!
            let channel = MockGatedNavigationChannel()
            channel.provider = provider
            channel.navigationControlGate = provider
            var uptime: TimeInterval = 1
            let transport = NiuBLEProjectionNavigationTransport(channel: channel, now: { uptime })
            let sender = try! NiuBLEProjectionSender(
                transport: transport,
                configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1, acknowledgementTimeout: 8)
            )
            deadlineModule.synchronizingBaudRate = true
            do {
                try sender.begin(fileData: syntheticPayload(count: 500), width: 345, height: 255, speedKmh: nil, now: 1)
                check(false, "an explicit pending speed switch blocks photo start")
            } catch {
                check(channel.writtenFrames.isEmpty, "no writes during speed sync")
            }
            deadlineModule.synchronizingBaudRate = false
            try! sender.begin(fileData: syntheticPayload(count: 500), width: 345, height: 255, speedKmh: nil, now: 1)
            uptime = 4.9
            provider.receiveNavigationNotification(legacyControlReplyFrame(module: deadlineModule, child: 1))
            check(channel.writtenFrames.count == 2, "first reply releases metadata within budget")
            uptime = 5
            provider.receiveNavigationNotification(legacyControlReplyFrame(module: deadlineModule, child: 2))
            _ = sender.tick(now: uptime)
            check(transport.state == .failed(.timedOut) && transport.pendingWriteCount == 0 &&
                  channel.writtenFrames.count == 2 && !sender.isActive,
                  "late metadata reply cannot extend the photo deadline or release JPEG")
            holder.invalidate()
        }

        let gateHandoff = NiuBLEAuthorizedNavigationHandoff()
        let gateModule = MockNavigationControlModule(context: handoffContext)
        _ = gateHandoff.resolve(context: handoffContext,
                                moduleFactory: { _ in gateModule })
        let gateProvider = gateHandoff.provider!
        let stoppedChannel = MockGatedNavigationChannel()
        stoppedChannel.navigationControlGate = gateProvider
        stoppedChannel.provider = gateProvider
        let stoppedTransport = NiuBLEProjectionNavigationTransport(channel: stoppedChannel,
                                                                   timeout: 2)
        let stoppedSender = try! NiuBLEProjectionSender(
            transport: stoppedTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.5)
        )
        try! stoppedSender.begin(fileData: syntheticPayload(count: 500),
                                 width: 345,
                                 height: 255,
                                 speedKmh: nil,
                                 now: 0)
        check(stoppedChannel.writtenFrames.count == 1,
              "queued data waits before either control reply")
        gateHandoff.invalidate()
        _ = stoppedSender.tick(now: 1)
        check(stoppedSender.state == .failed(.disconnected)
                && stoppedChannel.writtenFrames.count == 1
                && gateModule.cleanupCount == 1,
              "handoff invalidation stops queued data and fails the sender closed")

        // Real v2.1 wind photo channel: plain frames, two control confirmations,
        // 494-byte payload cap, observed write limit and group tail ACK.
        let v21Peer = UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")!
        let v21Context = NiuLiveVehicleConnectionContext(peerIdentifier: v21Peer,
                                                         connectionGeneration: 11,
                                                         protocolVersion: 21)
        let v21Wind = NiuWindPhotoChannel(context: v21Context, mtu: 512, key: "")
        check(v21Wind != nil && v21Wind?.protocolVersion == 21 && v21Wind?.isReady == true
                && v21Wind?.supportsV21NavigationControl == true
                && v21Wind?.targetID == 0x12
                && v21Wind?.navigationPreparation == NiuPhotoPreparation.unknown,
              "real v21 wind module instantiates without legacy AES navigation preparation")
        if let v21Wind {
            let legacyBlock = Data(repeating: 0x22, count: 16)
            check((try? v21Wind.protectNavigationControlPayload(legacyBlock)) == nil
                    && (try? v21Wind.unprotectNavigationControlReplyPayload(legacyBlock)) == nil,
                  "v21 wind module never uses the v20 AES control block")
            let v21Policy = (v21Wind as NiuBLEAuthorizedNavigationChecksumSource).fileChecksumPolicy
            check(v21Policy?.target == 0x12 && v21Policy?.algorithm == .sum16,
                  "v21 wind preset keeps V3/non-V4 target 0x12 and sum16")
        }
        check(NiuWindPhotoChannel(context: NiuLiveVehicleConnectionContext(
                    peerIdentifier: v21Peer, connectionGeneration: 0, protocolVersion: 21),
                                  mtu: 512, key: "") == nil,
              "unbound v21 channel context is rejected")
        check(NiuWindPhotoChannel(context: NiuLiveVehicleConnectionContext(
                    peerIdentifier: v21Peer, connectionGeneration: 11, protocolVersion: 20),
                                  mtu: 512, key: "") == nil,
              "v20 channel still requires its negotiated legacy key")
        check(NiuWindPhotoChannel.payloadLimit(mtu: 512, observed: 509,
                                               userLimit: 501, protocolVersion: 21) == 494
                && NiuWindPhotoChannel.payloadLimit(mtu: 453, observed: 450,
                                                    userLimit: 501, protocolVersion: 21) == 435
                && NiuWindPhotoChannel.payloadLimit(mtu: 512, observed: 509,
                                                    userLimit: 300, protocolVersion: 21) == 300
                && NiuWindPhotoChannel.payloadLimit(mtu: 512, observed: 509,
                                                    userLimit: 501, protocolVersion: 20) == 501,
              "v21 real channel caps payload at 494 and shrinks to observed write limit")
        let rejectedV21Wind = NiuWindPhotoChannel(context: v21Context, mtu: 512, key: "")!
        let wrongV21Generation = NiuLiveVehicleConnectionContext(peerIdentifier: v21Peer,
                                                                 connectionGeneration: 12,
                                                                 protocolVersion: 21)
        let wrongV21Handoff = NiuBLEAuthorizedNavigationHandoff()
        check(wrongV21Handoff.resolve(context: wrongV21Generation,
                                      moduleFactory: { _ in rejectedV21Wind }) == nil
                && rejectedV21Wind.isReady == false,
              "v21 real module is rejected and cleaned when generation changes")
        let wrongV21PeerChannel = NiuWindPhotoChannel(context: v21Context, mtu: 512, key: "")!
        let wrongV21Peer = NiuLiveVehicleConnectionContext(peerIdentifier: UUID(),
                                                           connectionGeneration: 11,
                                                           protocolVersion: 21)
        let wrongV21PeerHandoff = NiuBLEAuthorizedNavigationHandoff()
        check(wrongV21PeerHandoff.resolve(context: wrongV21Peer,
                                          moduleFactory: { _ in wrongV21PeerChannel }) == nil
                && wrongV21PeerChannel.isReady == false,
              "v21 real module is rejected for another device")
        if let v21Wind = NiuWindPhotoChannel(context: v21Context, mtu: 512, key: "") {
            // v2.1 must not issue the v20-only mode/status preparation writes.
            var v21PreparationWrites = 0
            v21Wind.writePreparation = { _, done in
                v21PreparationWrites += 1
                done(true)
            }
            let v21PrepProvider = NiuBLEAuthorizedNavigationModuleProvider(
                context: v21Context, module: v21Wind)
            check(v21PrepProvider.pollPhotoPreparation() == nil
                    && !v21PrepProvider.isPreparingPhoto
                    && v21PreparationWrites == 0,
                  "v21 real module skips v20-specific preparation writes")
            let v21Handoff = NiuBLEAuthorizedNavigationHandoff()
            let v21Caps = v21Handoff.resolve(context: v21Context,
                                             moduleFactory: { _ in v21Wind })
            let v21Provider = v21Handoff.provider
            check(v21Caps?.capabilities == NiuLiveAdapterCapabilitySet.bluetoothNavigation
                    && v21Provider?.isReady == true && v21Provider?.controlStage == .idle,
                  "real authorized v21 handoff binds the wind module")
            if let v21Provider {
            let smallWindChannel = MockGatedNavigationChannel()
            smallWindChannel.connectionGeneration = UInt32(v21Context.connectionGeneration)
            smallWindChannel.protocolVersion = 21
            smallWindChannel.mtu = 453
            smallWindChannel.maximumWriteLength = 450
            smallWindChannel.navigationControlGate = v21Provider
            smallWindChannel.provider = v21Provider
            let smallWindTransport = NiuBLEProjectionNavigationTransport(
                channel: smallWindChannel, timeout: 2)
            let smallReadiness = NiuBLEAuthorizedIntegration.readiness(
                profile: NiuAdaptiveNavigationImageProfile(),
                transport: smallWindTransport,
                fileChecksumPolicy: NiuBLEFileChecksumPolicy(versionTableV3: true,
                                                             versionTableV4: false))
            check(smallReadiness == .ready(usableBytes: 435),
                  "real v21 wind readiness shrinks to observed physical write length")
            let v21Gated = MockGatedNavigationChannel()
            v21Gated.connectionGeneration = UInt32(v21Context.connectionGeneration)
            v21Gated.protocolVersion = 21
            v21Gated.mtu = 512
            v21Gated.navigationControlGate = v21Provider
            v21Gated.provider = v21Provider
            var photoClock: TimeInterval = 0
            let v21RealTransport = NiuBLEProjectionNavigationTransport(channel: v21Gated, timeout: 2,
                                                                       now: { photoClock })
            let v21RealSender = try! NiuBLEProjectionSender(
                transport: v21RealTransport,
                configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                             maximumFileBytes: 65535,
                                                             chunkGroupSize: 30,
                                                             acknowledgementTimeout: 0.5,
                                                             checksum: .sum16)
            )
            let v21Payload = syntheticPayload(count: 1200)
            try! v21RealSender.begin(fileData: v21Payload, width: 345, height: 255,
                                     speedKmh: nil, now: 0)
            let v21Descriptor = v21RealSender.lastTransferDescriptor!
            check(v21Descriptor.payloadBudget == 494 && v21Descriptor.chunkCount == 3
                    && v21Descriptor.checksumValue == NiuBLEFileChecksum.sum16(v21Payload)
                    && v21RealTransport.usesWindChannel,
                  "real v21 sender builds 494-byte chunks and sum16 checksum")
            check(v21Gated.writtenFrames.count == 1
                    && v21Gated.writtenFrames[0] == NiuBLEImageFrame.start(
                        version: 21, target: 0x12,
                        chunkCount: Int(v21Descriptor.chunkCount),
                        fileChecksum: v21Descriptor.checksumValue)!,
                  "v21 start is the only frame released before first confirmation")
            func v21ControlReply(subtype: Int) -> Data {
                var frame = Data([0x5A, 0xA5, 0x00, 0x05, 0x8D, 0x12, UInt8(subtype)])
                let sum = frame.reduce(0) { ($0 + Int($1)) & 0xFF }
                frame.append(UInt8(sum))
                frame.append(0x96)
                return frame
            }
            func v21ChunkAck(index: UInt16) -> Data {
                let encoded = try! NiuBLEProjectionInnerAckCodec.encode(
                    echoedIndex: UInt32(index), status: .success)
                var frame = Data([0x5A, 0xA5, 0x00, 23, 0x8D, 0x12, 0x03])
                let indexValue = UInt32(index)
                frame.append(UInt8(truncatingIfNeeded: indexValue >> 24))
                frame.append(UInt8(truncatingIfNeeded: indexValue >> 16))
                frame.append(UInt8(truncatingIfNeeded: indexValue >> 8))
                frame.append(UInt8(truncatingIfNeeded: indexValue))
                frame.append(contentsOf: encoded.dropFirst(4))
                let sum = frame.reduce(0) { ($0 + Int($1)) & 0xFF }
                frame.append(UInt8(sum))
                frame.append(0x96)
                return frame
            }
            v21Provider.receiveNavigationNotification(v21ControlReply(subtype: 1))
            check(v21Gated.writtenFrames.count == 2
                    && v21Gated.writtenFrames[1] == NiuBLEImageFrame.info(
                        version: 21, target: 0x12, width: 345, height: 255,
                        jpegLength: 1200)!,
                  "v21 start reply releases only the plain image-info frame")
            photoClock = 2.7
            v21Provider.receiveNavigationNotification(v21ControlReply(subtype: 2))
            let v21ChunkFrames = Array(v21Gated.writtenFrames.dropFirst(2))
            check(v21Provider.controlState == NiuBLEAuthorizedNavigationModuleProvider.ControlState.ready
                    && v21ChunkFrames.count == Int(v21Descriptor.chunkCount)
                    && v21ChunkFrames.allSatisfy { $0.count <= 509 && $0.count >= 24 }
                    && v21ChunkFrames.allSatisfy { $0[0] == 0x5A && $0[1] == 0xA5 },
                  "v21 info reply releases plain chunks within the observed write limit")
            let v21Tail = v21Descriptor.chunkCount - 1
            let v21Ack = v21Provider.parseNavigationAcknowledgement(
                v21ChunkAck(index: v21Tail), sessionToken: v21RealTransport.sessionToken)
            check(v21Ack == NiuBLEProjectionAcknowledgement(
                    sessionToken: v21RealTransport.sessionToken,
                    confirmedThroughIndex: v21Tail),
                  "real v21 provider parses strict chunk group ACK")
            photoClock = 2.7 + 1.439
            _ = v21RealSender.tick(now: photoClock)
            check(v21RealSender.isActive && v21Gated.writtenFrames.count == 5,
                  "delayed v21 ACK does not replay the group after a short busy timeout")
            if let v21Ack {
                photoClock = 2.7 + 1.502
                try! v21RealSender.receive(v21Ack, now: photoClock)
            }
            check(v21RealSender.state == .completed,
                  "real v21 wind group tail business ACK completes the transfer")
            photoClock = 8
            try! v21RealSender.begin(fileData: v21Payload, width: 345, height: 255,
                                     speedKmh: nil, now: photoClock)
            v21Provider.receiveNavigationNotification(v21ControlReply(subtype: 1))
            v21Provider.receiveNavigationNotification(v21ControlReply(subtype: 2))
            let beforeTimeout = v21Gated.writtenFrames.count
            photoClock = 11.01
            _ = v21RealSender.tick(now: photoClock)
            check(v21RealSender.state == .failed(.acknowledgementTimeout(attempts: 1))
                    && v21Gated.writtenFrames.count == beforeTimeout,
                  "missing v21 ACK expires without blindly resending an unconfirmed group")
            let timeoutEvidence = v21RealSender.receiptTimeoutEvidence
            check(timeoutEvidence.isEligibleTimeout &&
                    timeoutEvidence.startWriteCompleted && timeoutEvidence.infoWriteCompleted &&
                    timeoutEvidence.tailWriteCompleted,
                  "v21 receipt timeout carries structured start/info/tail system write evidence")
            }
            v21Handoff.invalidate()
            check(v21Wind.isReady == false,
                  "invalidating the authorized handoff cleans up the real v21 module")
        }

        // Explicit cancel drops queued/in-flight writes and releases the photo
        // without pretending the transfer completed; stale completions are ignored.
        let v21CancelChannel = MockMixedChannel()
        v21CancelChannel.protocolVersion = 21
        v21CancelChannel.mtu = 512
        v21CancelChannel.maximumWriteLength = 509
        v21CancelChannel.supportsWriteWithoutResponse = false
        v21CancelChannel.autoComplete = false
        let v21CancelTransport = NiuBLEProjectionNavigationTransport(channel: v21CancelChannel,
                                                                      timeout: 2,
                                                                      now: { 0 })
        let v21CancelSender = try! NiuBLEProjectionSender(
            transport: v21CancelTransport,
            configuration: NiuBLEProjectionConfiguration(minimumFileBytes: 1,
                                                         maximumFileBytes: 65535,
                                                         chunkGroupSize: 30,
                                                         acknowledgementTimeout: 0.5)
        )
        try! v21CancelSender.begin(fileData: syntheticPayload(count: 1200),
                                   width: 345,
                                   height: 255,
                                   speedKmh: nil,
                                   now: 0)
        check(v21CancelSender.isActive && v21CancelTransport.pendingWriteCount > 0,
              "v21 sender queues control/data writes before cancel")
        v21CancelSender.cancel()
        check(!v21CancelSender.isActive && v21CancelTransport.pendingWriteCount == 0
                && v21CancelTransport.state == .idle && v21CancelSender.state == .idle,
              "cancel drops queued writes and releases the photo")
        let v21WritesAfterCancel = v21CancelChannel.writes.count
        if !v21CancelChannel.completions.isEmpty {
            v21CancelChannel.finishNext(.success(()))
        }
        check(v21CancelChannel.writes.count == v21WritesAfterCancel,
              "stale canceled write completion cannot trigger another write")
        try! v21CancelSender.begin(fileData: syntheticPayload(count: 400),
                                   width: 345,
                                   height: 255,
                                   speedKmh: nil,
                                   now: 1)
        check(v21CancelChannel.writes.count == v21WritesAfterCancel + 1,
              "canceled queued metadata/chunks are not replayed by the next transfer")
        v21CancelSender.cancel()
        v21CancelTransport.invalidate()

        // Stage timing/retransmit diagnostics from the real trace vocabulary.
        let diagnosticTrace = [
            NiuBLEProjectionTransferEvent(stage: .startQueued, at: 0, elapsed: 0,
                                          byteCount: 1200, chunkCount: 3),
            NiuBLEProjectionTransferEvent(stage: .startAccepted, at: 0.012, elapsed: 0.012,
                                          byteCount: 1200, chunkCount: 3),
            NiuBLEProjectionTransferEvent(stage: .infoAccepted, at: 0.025, elapsed: 0.025,
                                          byteCount: 1200, chunkCount: 3),
            NiuBLEProjectionTransferEvent(stage: .groupConfirmed, at: 0.090, elapsed: 0.090,
                                          byteCount: 1200, chunkCount: 3, index: 1),
            NiuBLEProjectionTransferEvent(stage: .retransmitRequested, at: 0.120, elapsed: 0.120,
                                          byteCount: 1200, chunkCount: 3, index: 1, missingCount: 2),
            NiuBLEProjectionTransferEvent(stage: .completed, at: 0.180, elapsed: 0.180,
                                          byteCount: 1200, chunkCount: 3)
        ]
        let diagnosticLine = NiuBLEProjectionTransferDiagnostics.summary(
            trace: diagnosticTrace, byteCount: 1200, chunkCount: 3)
        check(diagnosticLine.contains("开始确认 12ms")
                && diagnosticLine.contains("图片信息确认 25ms")
                && diagnosticLine.contains("全部确认 180ms")
                && diagnosticLine.contains("重传共 2 片")
                && diagnosticLine.contains("分片 3 · 字节 1200"),
              "stage timing and retransmit diagnostics summarize the real trace")
        let cancelledLine = NiuBLEProjectionTransferDiagnostics.summary(
            trace: [NiuBLEProjectionTransferEvent(stage: .cancelled, at: 0.050, elapsed: 0.050,
                                                  byteCount: 1200, chunkCount: 3)],
            byteCount: 1200, chunkCount: 3)
        check(cancelledLine.contains("已取消 50ms")
                && cancelledLine.contains("仪表画面未确认为已显示"),
              "cancel diagnostic reports the stage and does not claim display")

        do {
            check(NiuPhotoModel.allCases.filter { $0.showsVerificationBadge } == [.fxWind, .nxWindPlus, .fxWindPlus, .nlCiti2025, .nstCiti2026, .fsCiti2026, .nxtSport, .nxt2Citi2026, .nxt2Sport2026, .nxMarathon2026]
                    && !NiuPhotoModel.play.needsVerification
                    && NiuPhotoModel.nxWindPlus.needsVerification
                    && NiuPhotoModel.nxWindPlus.showsVerificationBadge
                    && NiuPhotoModel.nxWindPlus.verificationBadgeLabel == "未验证"
                    && NiuPhotoModel.fxWindPlus.needsVerification
                    && NiuPhotoModel.fxWindPlus.showsVerificationBadge
                    && NiuPhotoModel.fxWindPlus.verificationBadgeLabel == "未验证"
                    && NiuPhotoModel.nxtSport.needsVerification
                    && NiuPhotoModel.nxt2Citi2026.needsVerification
                    && NiuPhotoModel.nxt2Citi2026.showsVerificationBadge
                    && NiuPhotoModel.nxt2Sport2026.needsVerification
                    && NiuPhotoModel.nxt2Sport2026.showsVerificationBadge
                    && NiuPhotoModel.nxMarathon2026.needsVerification
                    && NiuPhotoModel.nxMarathon2026.showsVerificationBadge
                    && NiuPhotoModel.nxMarathon2026.verificationBadgeLabel == "未验证"
                    && !NiuPhotoModel.play.showsVerificationBadge,
                  "Play has a verified Android result")
            check(NiuBLEPlayCompatSchedule.supports(model: .play, protocolVersion: 20)
                    && !NiuBLEPlayCompatSchedule.supports(model: .play, protocolVersion: 21)
                    && !NiuBLEPlayCompatSchedule.supports(model: .nxtSport, protocolVersion: 20)
                    && !NiuBLEPlayCompatSchedule.supports(model: nil, protocolVersion: 20),
                  "Play compatibility is isolated to explicit Play + BLE20")
            check(NiuBLEPlayCompatSchedule.targetStartIntervalMilliseconds(chunks: 6) == 450
                    && NiuBLEPlayCompatSchedule.targetStartIntervalMilliseconds(chunks: 7) == 550
                    && NiuBLEPlayCompatSchedule.targetStartIntervalMilliseconds(chunks: 9) == 650
                    && NiuBLEPlayCompatSchedule.startIntervalMilliseconds(chunks: 9,
                                                                          userIntervalMilliseconds: 2_000) == 2_000
                    && NiuBLEPlayCompatSchedule.startIntervalMilliseconds(chunks: 9,
                                                                          userIntervalMilliseconds: 300,
                                                                          backlog: 9) == 900,
                  "Play compatibility start intervals preserve slower user pacing and backlog delay")
            let nowUnix: UInt32 = 1_700_000_000
            let specs = NiuBLEPlayCompatSchedule.initializationSpecs(nowUnix: nowUnix)!
            check(specs.map { $0.offsetMilliseconds } == [337, 394, 459, 509, 664, 711, 825, 962, 1039, 1210],
                  "Play initialization offsets match verified schedule")
            check(Data(specs[0].spec.header) == Data([0x01, 0x22, 0x00])
                    && specs[0].spec.plaintext == Data(NiuKqiCrypto.hexToBytes("4400040000000c000000000000000000"))
                    && specs[1].spec.plaintext == Data(NiuKqiCrypto.hexToBytes("0000000f"))
                        + NiuBLEPlayCompatSchedule.bigEndian32(nowUnix)
                        + NiuBLEPlayCompatSchedule.bigEndian32(nowUnix + 60)
                        + Data(NiuKqiCrypto.hexToBytes("0000000f")),
                  "Play initialization uses the checked plaintext layout and fresh timestamp")
            let overlay = NiuBLEPlayCompatSchedule.overlayPlaintext(hour: 14, minute: 7)!
            let overlaySpecs = NiuBLEPlayCompatSchedule.overlaySpecs(hour: 14, minute: 7)!
            check(overlay.count == 64
                    && Array(overlay.prefix(22)) == NiuKqiCrypto.hexToBytes("10002600011000290000100025001000270000100028")
                    && Array(overlay[22..<24]) == [14, 7]
                    && overlaySpecs.count == 4
                    && overlaySpecs.map { NiuKqiCrypto.bytesToHex($0.header) } == ["012203", "010202", "010201", "010200"]
                    && Data(overlaySpecs.flatMap { Array($0.plaintext) }) == overlay,
                  "Play overlay cleanup uses 64-byte zero-padded block and four headers")
            let prompt = NiuBLENavigationPrompt(turnCode: 2, distanceMeters: 0x92,
                                                progressPercent: 0, remainDecametres: 0x8B,
                                                etaHour: 11, etaMinute: 13, roadName: "秋竹路")
            let capturedPrompt = NiuKqiCrypto.hexToBytes(
                "1000260002100029009210002500100027008b1000280b0d10002a" +
                    "e7a78be7abb9e8b7af" + String(repeating: "00", count: 28))
            check(NiuBLENavigationPromptCodec.payload20(prompt) == Data(capturedPrompt),
                  "Real navigation prompt 64-byte block matches captured field layout")
            let promptFields = NiuBLENavigationPromptCodec.fields21(prompt)
            check(promptFields.count == 6
                    && promptFields[0] == Data(NiuKqiCrypto.hexToBytes("1000260002"))
                    && promptFields[5] == Data(NiuKqiCrypto.hexToBytes("10002a") + Array("秋竹路".utf8)),
                  "Protocol 21 real navigation prompt sends six ordinary fields")
            let promptFrames20 = try! NiuBLENavigationPromptCodec.frames20(prompt) { header, block in
                var frame = Data(header)
                frame.append(block)
                frame.append(0)
                return frame
            }
            check(promptFrames20?.count == 4 && promptFrames20?.allSatisfy { $0.count == 20 } == true,
                  "Protocol 20 real navigation prompt uses four protected frame blocks")
            let invalidFrame = try! NiuBLENavigationPromptCodec.frames20(prompt) { _, block in block }
            check(invalidFrame == nil, "An unframed navigation block is never sent")
            let cleanup = try! NiuBLENavigationPromptCodec.cleanupFrames(
                protocolVersion: 20, hour: 11, minute: 12
            ) { header, block in
                try NiuBLEPlayCompatSchedule.protectedFrame(header: header, plaintext: block) { _ in
                    Data(repeating: 0x5a, count: 16)
                }
            }
            check(cleanup?.map { Array($0.prefix(3)) } == NiuBLEPlayCompatSchedule.overlayHeaders &&
                  cleanup?.allSatisfy { $0.count == 20 } == true,
                  "Protocol 20 cleanup preserves complete frames from the authorized provider")

            var virtualNow: TimeInterval = 0
            var sent: [(TimeInterval, Data)] = []
            var outcome: NiuBLEPlayCompatOutcome?
            var outcomeAt: TimeInterval?
            let codec = NiuBLEPlayCompatCodec(
                isReady: { true },
                protectedFrame: { header, plaintext in
                    var frame = Data(header)
                    frame.append(plaintext)
                    frame.append(0)
                    return frame
                },
                startFrame: { _, _ in Data(repeating: 0x0D, count: 20) },
                infoFrame: { _, _, _ in Data(repeating: 0x0E, count: 20) },
                chunkFrame: { index, _ in
                    Data([0x04, UInt8(truncatingIfNeeded: index)]) + Data(repeating: 0xAA, count: 18)
                },
                rejectionReason: { data in data == Data([0xCD]) ? "开始传输 · 仪表异常回执 CD" : nil },
                chunkAcknowledgement: { _, _, _ in nil }
            )
            let session = NiuBLEPlayCompatSession(
                codec: codec,
                sendFrame: { frame, completion in
                    sent.append((virtualNow, frame))
                    completion(.success(()))
                },
                clock: { virtualNow },
                unixNow: { nowUnix },
                localHourMinute: { (14, 7) },
                schedule: { _, _ in return {} },
                log: { _ in }
            )
            let chunkFrames = [
                Data([0x04, 0x00]) + Data(repeating: 0xAA, count: 18),
                Data([0x04, 0x01]) + Data(repeating: 0xAA, count: 18)
            ]
            let plan = NiuBLEPlayCompatPlan(byteCount: 1_000, chunkCount: 2, payloadBudget: 501,
                                            ackGroupSize: 30,
                                            startFrame: Data(repeating: 0x0D, count: 20),
                                            infoFrame: Data(repeating: 0x0E, count: 20),
                                            chunkFrames: chunkFrames,
                                            userIntervalMilliseconds: 300,
                                            persistent: true)
            try! session.submit(plan: plan) { outcome = $0; outcomeAt = virtualNow }
            let firstCompletionDeadline = TimeInterval(
                NiuBLEPlayCompatSchedule.firstImageDelayMilliseconds
                    + NiuBLEPlayCompatSchedule.firstChunkOffsetMilliseconds
                    + NiuBLEPlayCompatSchedule.chunkSpacingMilliseconds * max(0, chunkFrames.count - 1)
            ) / 1000 + 0.05
            while virtualNow <= firstCompletionDeadline && outcome == nil {
                session.pump()
                if outcome == nil { virtualNow += 0.001 }
            }
            let firstInit = sent.first
            let overlayHeaders: Set<Data> = [
                Data([0x01, 0x22, 0x03]), Data([0x01, 0x02, 0x02]),
                Data([0x01, 0x02, 0x01]), Data([0x01, 0x02, 0x00])
            ]
            let overlayBatch = sent.filter { overlayHeaders.contains(Data($0.1.prefix(3))) }
            let photoStart = sent.first { $0.1 == plan.startFrame }
            let photoInfo = sent.first { $0.1 == plan.infoFrame }
            let chunkSends = sent.filter { ($0.1.first ?? 0) == 0x04 }
            check(outcome?.completed == true
                    && outcome?.cancelled == false
                    && outcome?.businessConfirmed == false
                    && outcome?.ackGroups == 0
                    && outcome?.writtenChunks == 2,
                  "Play compatibility completes all written chunks without fabricating a business ACK")
            check(outcomeAt != nil && chunkSends.count == 2 && outcomeAt! >= chunkSends[1].0,
                  "Play compatibility outcome is available only after the final chunk write")
            check(firstInit != nil && abs(firstInit!.0 - 0.337) < 0.004
                    && overlayBatch.count == 4
                    && photoStart != nil && photoStart!.0 >= 1.299
                    && photoInfo != nil && abs((photoInfo!.0 - photoStart!.0) - 0.150) < 0.004
                    && chunkSends.count == 2
                    && abs((chunkSends[0].0 - photoStart!.0) - 0.240) < 0.004
                    && chunkSends[1].0 - chunkSends[0].0 >= 0.0155,
                  "Play compatibility schedules init/overlay/photo offsets and chunk spacing")
            var stopOutcome: NiuBLEPlayCompatOutcome?
            var stopSubmitError: Error?
            do {
                try session.submit(plan: plan) { stopOutcome = $0 }
            } catch {
                stopSubmitError = error
            }
            let queuedForStop = session.hasActivePhoto && session.isTimelineActive
            session.stop(reason: "测试停止")
            check(stopSubmitError == nil && queuedForStop
                    && stopOutcome?.completed == false
                    && stopOutcome?.cancelled == true
                    && !session.hasPendingWork && !session.isTimelineActive,
                  "Play compatibility stop cancels queued work and clears timers")

            var rejected: NiuBLEPlayCompatOutcome?
            let rejectSession = NiuBLEPlayCompatSession(
                codec: codec,
                sendFrame: { _, completion in completion(.success(())) },
                clock: { virtualNow },
                unixNow: { nowUnix },
                localHourMinute: { (14, 7) },
                schedule: { _, _ in return {} },
                log: { _ in }
            )
            var rejectSubmitError: Error?
            do {
                try rejectSession.submit(plan: plan) { rejected = $0 }
            } catch {
                rejectSubmitError = error
            }
            check(rejectSubmitError == nil && rejectSession.receiveNotification(Data([0xCD]))
                    && rejected?.completed == false
                    && rejected?.cancelled == false
                    && rejected?.stage == "开始传输"
                    && !rejectSession.hasPendingWork
                    && !rejectSession.isTimelineActive,
                  "Play compatibility explicit rejection stops at the failed stage without inventing success")
        }

        if failures == 0 {
            print("NiuBLEProjectionSmoke: PASS (\(total) checks)")
        } else {
            print("NiuBLEProjectionSmoke: FAIL (\(failures) checks)")
            fflush(stdout)
            exit(1)
        }
    }

    private static func smokeWheelParsingChecks() {
        let now: Int64 = 1_700_000_000_000
        func envelope(_ data: [String: Any], status: Any = 0, sn: String? = nil) -> [String: Any] {
            var body = data
            if let sn { body["sn"] = sn }
            return ["status": status, "data": body]
        }
        let representative = envelope([
            "front_wheel_pressure": "2.2",
            "back_wheel_pressure": 2.4,
            "front_wheel_temperature": 15,
            "back_wheel_temperature": 0,
            "front_wheel_update_timestamp": now / 1000,
            "back_wheel_update_timestamp": String(now - 1000)
        ], sn: "TEST1234")
        let info = NiuKqiCloud.parseWheelInfo(response: representative, sn: "TEST1234", nowMilliseconds: now)
        precondition(info?.frontPressureBar?.value == 2.2 &&
                     info?.frontPressureBar?.updatedAtMilliseconds == now &&
                     info?.backPressureBar?.value == 2.4 &&
                     info?.backPressureBar?.updatedAtMilliseconds == now - 1000 &&
                     info?.frontTemperatureC?.value == 15 &&
                     info?.backTemperatureC?.value == 0)

        let partial = NiuKqiCloud.parseWheelInfo(
            response: envelope([
                "front_wheel_pressure": true,
                "back_wheel_pressure": "2.3",
                "front_wheel_temperature": "NaN",
                "back_wheel_temperature": -12,
                "front_wheel_update_timestamp": now,
                "back_wheel_update_timestamp": now
            ]), sn: "TEST1234", nowMilliseconds: now)
        precondition(partial?.frontPressureBar == nil &&
                     partial?.backPressureBar?.value == 2.3 &&
                     partial?.frontTemperatureC == nil &&
                     partial?.backTemperatureC?.value == -12)

        let invalid = envelope([
            "front_wheel_pressure": 0,
            "back_wheel_pressure": -1,
            "front_wheel_temperature": 999,
            "back_wheel_temperature": "null",
            "front_wheel_update_timestamp": now,
            "back_wheel_update_timestamp": now
        ])
        precondition(NiuKqiCloud.parseWheelInfo(response: invalid, sn: "TEST1234", nowMilliseconds: now) == nil)
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope(["front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": now], status: 1), sn: "TEST1234", nowMilliseconds: now) == nil)
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope(["front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": now], sn: "OTHER123"), sn: "TEST1234", nowMilliseconds: now) == nil)
        var offlineBody: [String: Any] = [
            "front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": now,
            "ss_online_sta": 0
        ]
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope(offlineBody), sn: "TEST1234",
                                                nowMilliseconds: now)?.frontPressureBar?.value == 2.2)
        offlineBody["ss_online_sta"] = 1
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope(offlineBody), sn: "TEST1234",
                                                nowMilliseconds: now)?.frontPressureBar?.value == 2.2)

        let maxAge = NiuKqiCloud.wheelHistoryMaximumAgeMilliseconds
        let future = NiuKqiCloud.wheelFreshnessFutureToleranceMilliseconds
        let staleLegacy = NiuKqiCloud.parseWheelInfo(response: envelope([
            "front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": now - NiuKqiCloud.wheelFreshnessMaximumAgeMilliseconds - 1
        ]), sn: "TEST1234", nowMilliseconds: now)
        precondition(staleLegacy?.frontPressureBar?.value == 2.2 &&
                     staleLegacy?.frontPressureBar?.historicalAllowed == true &&
                     staleLegacy?.frontPressureBar.map {
                         NiuKqiCloud.isHistoricalWheelReading($0, nowMilliseconds: now)
                     } == true)
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope([
            "front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": now - maxAge
        ]), sn: "TEST1234", nowMilliseconds: now) != nil)
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope([
            "front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": now - maxAge - 1
        ]), sn: "TEST1234", nowMilliseconds: now) == nil)
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope([
            "front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": now + future
        ]), sn: "TEST1234", nowMilliseconds: now) != nil)
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope([
            "front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": now + future + 1
        ]), sn: "TEST1234", nowMilliseconds: now) == nil)
        precondition(NiuKqiCloud.parseWheelInfo(response: envelope([
            "front_wheel_pressure": 2.2,
            "front_wheel_update_timestamp": true
        ]), sn: "TEST1234", nowMilliseconds: now) == nil)
        let infoTimestampOnly = NiuKqiCloud.parseWheelInfo(response: envelope([
            "front_wheel_pressure": 2.2,
            "back_wheel_pressure": 2.01,
            "infoTimestamp": now - 110_000,
            "ss_online_sta": 0
        ]), sn: "TEST1234", nowMilliseconds: now)
        precondition(infoTimestampOnly?.frontPressureBar?.value == 2.2 &&
                     infoTimestampOnly?.backPressureBar?.value == 2.01 &&
                     infoTimestampOnly?.frontPressureBar?.updatedAtMilliseconds == now - 110_000 &&
                     infoTimestampOnly?.frontPressureBar?.historicalAllowed == true &&
                     infoTimestampOnly?.frontPressureBar.map {
                         NiuKqiCloud.isHistoricalWheelReading($0, nowMilliseconds: now)
                     } == true)

        let domestic = NiuKqiCloudSession(token: "test-session-token", region: .domestic, appId: "test-app")
        let overseas = NiuKqiCloudSession(token: "test-session-token", region: .overseas, appId: "test-app")
        precondition(NiuKqiCloud.wheelRealtimeURL(domestic, sn: "TEST1234") ==
            "https://app-api.niu.com/v5/tire_gauge/realtime?sn=TEST1234")
        precondition(NiuKqiCloud.wheelRealtimeURL(overseas, sn: "AB_12-34") ==
            "https://app-api-fk.niu.com/v5/tire_gauge/realtime?sn=AB_12-34")
        precondition(NiuKqiCloud.wheelRealtimeURL(domestic, sn: "") == nil &&
            NiuKqiCloud.wheelRealtimeURL(domestic, sn: "bad sn") == nil &&
            NiuKqiCloud.wheelRealtimeURL(domestic, sn: "../other") == nil)
        precondition(NiuKqiCloud.wheelIndexInfoURL(domestic, sn: "TEST1234") ==
            "https://app-api.niu.com/v5/scooter/motor_data/index_info?sn=TEST1234")

        let realtimeNow: Int64 = 1_700_000_000_000
        func makeWheel(_ pressure: Any, _ temperature: Any, _ lastupdate: Any,
                       paired: Any = true, connected: Any = true) -> [String: Any] {
            let status: [String: Any] = ["paired": paired, "connected": connected]
            let wheel: [String: Any] = [
                "pressure": pressure,
                "temperature": temperature,
                "lastupdate": lastupdate,
                "status": status,
            ]
            return wheel
        }
        func makeRealPayload(_ front: [String: Any], _ rear: [String: Any],
                             status: Any = 0, sn: String? = nil) -> [String: Any] {
            var data: [String: Any] = ["front": front, "rear": rear]
            if let sn { data["sn"] = sn }
            let response: [String: Any] = ["status": status, "data": data]
            return response
        }

        let realtimeFront = makeWheel(2.15, 0, realtimeNow / 1000, paired: true, connected: false)
        let realtimeRear = makeWheel("2.23", "12", String(realtimeNow / 1000 - 20),
                                     paired: true, connected: false)
        let realtimePayload = makeRealPayload(realtimeFront, realtimeRear)
        let realtimeInfo = NiuKqiCloud.parseWheelRealtime(
            response: realtimePayload, sn: "TEST1234", nowMilliseconds: realtimeNow)
        precondition(realtimeInfo?.frontPressureBar?.value == 2.15 &&
            realtimeInfo?.frontPressureBar?.updatedAtMilliseconds == realtimeNow &&
            realtimeInfo?.frontTemperatureC?.value == 0 &&
            realtimeInfo?.backPressureBar?.value == 2.23 &&
            realtimeInfo?.backPressureBar?.updatedAtMilliseconds == realtimeNow - 20_000 &&
            realtimeInfo?.backTemperatureC?.value == 12)
        precondition(realtimeInfo?.frontPressureBar?.historicalAllowed == true &&
            realtimeInfo?.backTemperatureC?.disconnected == true &&
            realtimeInfo?.frontPressureBar.map {
                NiuKqiCloud.isDisplayableWheelReading($0, nowMilliseconds: realtimeNow) &&
                    NiuKqiCloud.isHistoricalWheelReading($0, nowMilliseconds: realtimeNow) &&
                    !NiuKqiCloud.isFreshWheelReading($0, nowMilliseconds: realtimeNow)
            } == true)
        let realtimeBoth = NiuKqiCloud.wheelDisplayState(
            realtimeInfo, pressureRequested: true, temperatureRequested: true,
            nowMilliseconds: realtimeNow)
        precondition(realtimeBoth.frontPressureBar == 2.15 && realtimeBoth.backPressureBar == 2.23 &&
            realtimeBoth.frontTemperatureC == 0 && realtimeBoth.backTemperatureC == 12 &&
            realtimeBoth.frontHistorical && realtimeBoth.backHistorical)
        let realtimePressureOnly = NiuKqiCloud.wheelDisplayState(
            realtimeInfo, pressureRequested: true, temperatureRequested: false,
            nowMilliseconds: realtimeNow)
        precondition(realtimePressureOnly.frontPressureBar == 2.15 &&
            realtimePressureOnly.frontTemperatureC == nil &&
            realtimePressureOnly.backTemperatureC == nil)
        let realtimeOff = NiuKqiCloud.wheelDisplayState(
            realtimeInfo, pressureRequested: false, temperatureRequested: false,
            nowMilliseconds: realtimeNow)
        precondition(realtimeOff == NiuKqiCloudWheelDisplayState())

        let freshFront = makeWheel(2.2, 25, realtimeNow / 1000)
        let freshRear = makeWheel(2.4, 26, realtimeNow / 1000)
        let freshPayload = makeRealPayload(freshFront, freshRear)
        let freshInfo = NiuKqiCloud.parseWheelRealtime(
            response: freshPayload, sn: "TEST1234", nowMilliseconds: realtimeNow)
        let freshState = NiuKqiCloud.wheelDisplayState(
            freshInfo, pressureRequested: true, temperatureRequested: true,
            nowMilliseconds: realtimeNow + 1_000)
        precondition(freshState.frontPressureBar == 2.2 && freshState.backTemperatureC == 26 &&
            !freshState.frontHistorical && !freshState.backHistorical)
        precondition(freshInfo?.frontPressureBar.map {
            NiuKqiCloud.isFreshWheelReading($0, nowMilliseconds: realtimeNow + 1_000)
        } == true)

        let historicalFront = makeWheel(2.1, 10, realtimeNow / 1000 - 70,
                                        paired: true, connected: false)
        let historicalRear = makeWheel(2.3, 12, realtimeNow / 1000 - 90,
                                       paired: true, connected: false)
        let historicalPayload = makeRealPayload(historicalFront, historicalRear)
        let historicalInfo = NiuKqiCloud.parseWheelRealtime(
            response: historicalPayload, sn: "TEST1234", nowMilliseconds: realtimeNow)
        // Ultra uses pressure only. Historical temperature on the same wheel
        // must not hide a fresh pressure or mark the other wheel as current.
        let mixedWheelInfo = NiuKqiCloudWheelInfo(
            frontPressureBar: freshInfo?.frontPressureBar, backPressureBar: historicalInfo?.backPressureBar,
            frontTemperatureC: historicalInfo?.frontTemperatureC, backTemperatureC: freshInfo?.backTemperatureC)
        let pressureOnly = NiuKqiCloud.wheelDisplayState(
            mixedWheelInfo, pressureRequested: true, temperatureRequested: false,
            nowMilliseconds: realtimeNow)
        precondition(pressureOnly.frontPressureBar == 2.2 && !pressureOnly.frontHistorical &&
                     pressureOnly.backHistorical && pressureOnly.frontTemperatureC == nil)
        let historicalState = NiuKqiCloud.wheelDisplayState(
            historicalInfo, pressureRequested: true, temperatureRequested: false,
            nowMilliseconds: realtimeNow)
        precondition(historicalState.frontPressureBar == 2.1 && historicalState.backPressureBar == 2.3 &&
            historicalState.frontHistorical && historicalState.backHistorical)
        let tooOldState = NiuKqiCloud.wheelDisplayState(
            historicalInfo, pressureRequested: true, temperatureRequested: true,
            nowMilliseconds: realtimeNow + NiuKqiCloud.wheelHistoryMaximumAgeMilliseconds)
        precondition(tooOldState.frontPressureBar == nil && tooOldState.backPressureBar == nil &&
            !tooOldState.frontHistorical && !tooOldState.backHistorical)

        var unpairedFront = freshFront
        let unpairedStatus: [String: Any] = ["paired": false, "connected": true]
        unpairedFront["status"] = unpairedStatus
        let unpairedInfo = NiuKqiCloud.parseWheelRealtime(
            response: makeRealPayload(unpairedFront, freshRear),
            sn: "TEST1234", nowMilliseconds: realtimeNow)
        precondition(unpairedInfo?.frontPressureBar == nil &&
            unpairedInfo?.backPressureBar?.value == 2.4)

        var missingFront = freshFront
        missingFront.removeValue(forKey: "lastupdate")
        let missingInfo = NiuKqiCloud.parseWheelRealtime(
            response: makeRealPayload(missingFront, freshRear),
            sn: "TEST1234", nowMilliseconds: realtimeNow)
        precondition(missingInfo?.frontPressureBar == nil &&
            missingInfo?.backPressureBar?.value == 2.4)

        let wrongSN = makeRealPayload(freshFront, freshRear, sn: "OTHER123")
        precondition(NiuKqiCloud.parseWheelRealtime(
            response: wrongSN, sn: "TEST1234", nowMilliseconds: realtimeNow) == nil)
        let invalidStatus = makeRealPayload(freshFront, freshRear, status: 1)
        precondition(NiuKqiCloud.parseWheelRealtime(
            response: invalidStatus, sn: "TEST1234", nowMilliseconds: realtimeNow) == nil)
        var futureFront = freshFront
        futureFront["lastupdate"] = realtimeNow +
            NiuKqiCloud.wheelFreshnessFutureToleranceMilliseconds + 1
        let futureInfo = NiuKqiCloud.parseWheelRealtime(
            response: makeRealPayload(futureFront, freshRear),
            sn: "TEST1234", nowMilliseconds: realtimeNow)
        precondition(futureInfo?.frontPressureBar == nil && futureInfo?.backPressureBar?.value == 2.4)
        var offlineData: [String: Any] = ["front": freshFront, "rear": freshRear, "ss_online_sta": 0]
        offlineData["front"] = freshFront
        let offlinePayload: [String: Any] = ["status": 0, "data": offlineData]
        precondition(NiuKqiCloud.parseWheelRealtime(
            response: offlinePayload, sn: "TEST1234", nowMilliseconds: realtimeNow)?.frontPressureBar?.value == 2.2 &&
            NiuKqiCloud.parseWheelRealtime(
                response: offlinePayload, sn: "TEST1234", nowMilliseconds: realtimeNow)?.backPressureBar?.value == 2.4)
        let booleanFront = makeWheel(true, 12, realtimeNow / 1000)
        let booleanInfo = NiuKqiCloud.parseWheelRealtime(
            response: makeRealPayload(booleanFront, freshRear),
            sn: "TEST1234", nowMilliseconds: realtimeNow)
        precondition(booleanInfo?.frontPressureBar == nil &&
            booleanInfo?.frontTemperatureC?.value == 12)

        let domesticAgent =
            "manager/5.12.2 (ios; iPhone);lang=zh-CN;clientIdentifier=Domestic;timezone=Asia/Shanghai"
        let overseasAgent =
            "manager/5.12.2 (ios; iPhone);lang=zh-CN;clientIdentifier=Overseas;timezone=Asia/Shanghai"
        precondition(NiuKqiCloud.userAgent(forHost: "account.niu.com") == domesticAgent &&
            NiuKqiCloud.userAgent(forHost: "app-api.niu.com") == domesticAgent &&
            NiuKqiCloud.userAgent(forHost: "ACCOUNT.NIU.COM") == domesticAgent &&
            NiuKqiCloud.userAgent(forHost: "App-Api.Niu.Com") == domesticAgent)
        precondition(NiuKqiCloud.userAgent(forHost: "account-fk.niu.com") == overseasAgent &&
            NiuKqiCloud.userAgent(forHost: "app-api-fk.niu.com") == overseasAgent &&
            NiuKqiCloud.userAgent(forHost: "account.niu.com.evil.test") == overseasAgent &&
            NiuKqiCloud.userAgent(forHost: "evil-account.niu.com") == overseasAgent &&
            NiuKqiCloud.userAgent(forHost: "account.niu.com.") == overseasAgent &&
            NiuKqiCloud.userAgent(forHost: nil) == overseasAgent)
        precondition(NiuKqiCloud.userAgent(forURLString: domestic.region.accountHost + "v3/api/oauth2/token") ==
            domesticAgent &&
            NiuKqiCloud.userAgent(forURLString: NiuKqiCloud.wheelRealtimeURL(domestic, sn: "TEST1234")!) ==
            domesticAgent &&
            NiuKqiCloud.userAgent(forURLString: NiuKqiCloud.wheelIndexInfoURL(domestic, sn: "TEST1234")!) ==
            domesticAgent)
        precondition(NiuKqiCloud.userAgent(forURLString: overseas.region.accountHost + "v3/api/oauth2/token") ==
            overseasAgent &&
            NiuKqiCloud.userAgent(forURLString: NiuKqiCloud.wheelRealtimeURL(overseas, sn: "TEST1234")!) ==
            overseasAgent &&
            NiuKqiCloud.userAgent(forURLString: NiuKqiCloud.wheelIndexInfoURL(overseas, sn: "TEST1234")!) ==
            overseasAgent &&
            NiuKqiCloud.userAgent(forURLString: "https://account.niu.com.evil.test/v3/api/oauth2/token") ==
            overseasAgent)

        precondition(NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 404, cloudStatus: nil) &&
            NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 500, cloudStatus: nil) &&
            NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 200, cloudStatus: nil) &&
            NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 200, cloudStatus: 1) &&
            NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 200, cloudStatus: 20021) &&
            NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 403, cloudStatus: nil))
        precondition(!NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 200, cloudStatus: 1131) &&
            !NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 404, cloudStatus: 1131) &&
            !NiuKqiCloud.wheelRealtimeFallbackAllowed(httpStatus: 401, cloudStatus: nil))

        func outcome(_ response: [String: Any]) -> NiuKqiCloud.WheelRealtimeOutcome {
            NiuKqiCloud.wheelRealtimeOutcome(response: response, sn: "TEST1234",
                                             nowMilliseconds: realtimeNow)
        }
        if case .noSupportedReadings = outcome(["status": 0]) {} else {
            preconditionFailure("absent data should be fallback-eligible")
        }
        if case .noSupportedReadings = outcome(["status": 0, "data": [String: Any]()]) {} else {
            preconditionFailure("empty data should be fallback-eligible")
        }
        if case .noSupportedReadings = outcome(makeRealPayload(
            makeWheel(true, "NaN", realtimeNow / 1000), [String: Any]())) {} else {
            preconditionFailure("no supported readings should be fallback-eligible")
        }
        let bothUnpaired = makeRealPayload(
            makeWheel(2.2, 25, realtimeNow / 1000, paired: false, connected: true),
            makeWheel(2.4, 26, realtimeNow / 1000, paired: false, connected: true))
        if case .unusable = outcome(bothUnpaired) {} else {
            preconditionFailure("both explicitly unpaired wheels must not fall back")
        }
        let malformedNested = makeRealPayload(
            makeWheel(2.2, 25, realtimeNow / 1000, paired: "maybe", connected: true),
            [String: Any]())
        if case .unusable = outcome(malformedNested) {} else {
            preconditionFailure("malformed nested status must not fall back")
        }
        if case .unusable = outcome(makeRealPayload(
            freshFront, freshRear, status: 1131)) {} else {
            preconditionFailure("auth business status must not fall back")
        }
        if case .unusable = outcome(makeRealPayload(
            freshFront, freshRear, status: "bad")) {} else {
            preconditionFailure("malformed envelope status must not fall back")
        }
        let topWrongNoData: [String: Any] = ["status": 0, "sn": "OTHER123"]
        if case .identityMismatch = outcome(topWrongNoData) {} else {
            preconditionFailure("top-level SN mismatch must be checked before absent data")
        }
        let partialHistorical = makeRealPayload(historicalFront, [String: Any]())
        let partialInfo = NiuKqiCloud.parseWheelRealtime(
            response: partialHistorical, sn: "TEST1234", nowMilliseconds: realtimeNow)
        let partialState = NiuKqiCloud.wheelDisplayState(
            partialInfo, pressureRequested: true, temperatureRequested: false,
            nowMilliseconds: realtimeNow)
        precondition(partialState.frontPressureBar == 2.1 &&
            partialState.frontHistorical && !partialState.backHistorical &&
            partialState.backPressureBar == nil)
    }

    private static func makeSyntheticJPEG(
        width: Int,
        height: Int,
        precision: UInt8 = 8,
        frameMarker: UInt8 = 0xC0,
        components: [(UInt8, UInt8, UInt8)] = [(1, 0x22, 0), (2, 0x11, 1), (3, 0x11, 1)],
        includeSOS: Bool = true,
        includeEOI: Bool = true,
        trailingScanBytes: [UInt8] = [0x11, 0x22],
        trailingAfterEOI: [UInt8] = [],
        scanSelectors: [UInt8]? = nil,
        scanSS: UInt8 = 0,
        scanSE: UInt8 = 63,
        scanAhAl: UInt8 = 0,
        appSegments: [(UInt8, [UInt8])] = []
    ) -> Data {
        var bytes: [UInt8] = [0xFF, 0xD8]
        for (marker, payload) in appSegments {
            bytes.append(0xFF)
            bytes.append(marker)
            let length = payload.count + 2
            bytes.append(UInt8((length >> 8) & 0xFF))
            bytes.append(UInt8(length & 0xFF))
            bytes.append(contentsOf: payload)
        }
        bytes.append(0xFF)
        bytes.append(frameMarker)
        let sofLength = 8 + 3 * components.count
        bytes.append(UInt8((sofLength >> 8) & 0xFF))
        bytes.append(UInt8(sofLength & 0xFF))
        bytes.append(precision)
        bytes.append(UInt8((height >> 8) & 0xFF))
        bytes.append(UInt8(height & 0xFF))
        bytes.append(UInt8((width >> 8) & 0xFF))
        bytes.append(UInt8(width & 0xFF))
        bytes.append(UInt8(components.count))
        for (id, hv, table) in components {
            bytes.append(id)
            bytes.append(hv)
            bytes.append(table)
        }
        if includeSOS {
            let selectors = scanSelectors ?? components.map { $0.0 }
            let count = selectors.count
            bytes.append(0xFF)
            bytes.append(0xDA)
            let sosLength = 6 + 2 * count
            bytes.append(UInt8((sosLength >> 8) & 0xFF))
            bytes.append(UInt8(sosLength & 0xFF))
            bytes.append(UInt8(count))
            for selector in selectors {
                bytes.append(selector)
                bytes.append(0x00)
            }
            bytes.append(scanSS)
            bytes.append(scanSE)
            bytes.append(scanAhAl)
            bytes.append(contentsOf: trailingScanBytes)
        }
        if includeEOI {
            bytes.append(0xFF)
            bytes.append(0xD9)
        }
        bytes.append(contentsOf: trailingAfterEOI)
        return Data(bytes)
    }

    private static func legacyChunkFrame(command: UInt8, index: UInt16, payload: Data) -> Data {
        var frame = Data(capacity: payload.count + 8)
        frame.append(command)
        let indexValue = UInt32(index)
        frame.append(UInt8(truncatingIfNeeded: indexValue >> 24))
        frame.append(UInt8(truncatingIfNeeded: indexValue >> 16))
        frame.append(UInt8(truncatingIfNeeded: indexValue >> 8))
        frame.append(UInt8(truncatingIfNeeded: indexValue))
        let size = UInt16(payload.count)
        frame.append(UInt8(truncatingIfNeeded: size >> 8))
        frame.append(UInt8(truncatingIfNeeded: size))
        frame.append(payload)
        var sum = 0
        for byte in frame {
            sum = (sum + Int(byte)) & 0xFF
        }
        frame.append(UInt8(sum))
        return frame
    }

    private static func syntheticPayload(count: Int) -> Data {
        var data = Data(capacity: count)
        var state: UInt32 = 0x1234_5678
        for _ in 0..<count {
            state = state &* 1_664_525 &+ 1_013_904_223
            data.append(UInt8((state >> 24) & 0xFF))
        }
        return data
    }

    private static func rawInnerAck(echoedIndex: UInt32,
                                    status: UInt8,
                                    count: UInt8,
                                    missing: [UInt16]) -> Data {
        var data = Data(capacity: NiuBLEProjectionInnerAck.encodedLength)
        data.append(UInt8(truncatingIfNeeded: echoedIndex >> 24))
        data.append(UInt8(truncatingIfNeeded: echoedIndex >> 16))
        data.append(UInt8(truncatingIfNeeded: echoedIndex >> 8))
        data.append(UInt8(truncatingIfNeeded: echoedIndex))
        data.append(status)
        data.append(count)
        for slot in 0..<NiuBLEProjectionInnerAck.maximumMissingCount {
            let value = slot < missing.count ? missing[slot] : 0
            data.append(UInt8(truncatingIfNeeded: value >> 8))
            data.append(UInt8(truncatingIfNeeded: value))
        }
        return data
    }

    private static func sum16(_ data: Data) -> UInt32 {
        var total: UInt32 = 0
        for byte in data {
            total = (total + UInt32(byte)) & 0xFFFF
        }
        return total
    }
}
