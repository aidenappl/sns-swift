import Foundation
@testable import SNS
import SNSProto

/// In-memory Keychain. `locked` is the device before its first unlock:
/// every read and write fails as `errSecInteractionNotAllowed` does.
final class MemorySecureStore: SecureStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var isLocked = false

    var locked: Bool {
        get { lock.withLock { isLocked } }
        set { lock.withLock { isLocked = newValue } }
    }

    func string(for key: String) throws -> String? {
        try lock.withLock {
            if isLocked { throw SecureStoreUnavailable(status: -25308) }
            return values[key]
        }
    }

    func set(_ value: String?, for key: String) throws {
        try lock.withLock {
            if isLocked { throw SecureStoreUnavailable(status: -25308) }
            values[key] = value
        }
    }

    /// The stored value, whatever the lock (for assertions).
    func peek(_ key: String) -> String? { lock.withLock { values[key] } }
    func put(_ value: String?, _ key: String) { lock.withLock { values[key] = value } }
}

/// In-memory defaults. `wipe` is what a reinstall does to them.
final class MemoryStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func data(for key: String) -> Data? { lock.withLock { values[key] } }
    func set(_ data: Data?, for key: String) { lock.withLock { values[key] = data } }
    func wipe() { lock.withLock { values = [:] } }
}

final class FakeClock: SNSClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

final class FakeDevice: DeviceEnvironment, @unchecked Sendable {
    private let lock = NSLock()
    private var snap: DeviceSnapshot = {
        var snap = DeviceSnapshot()
        snap.model = "iPhone17,1"
        snap.osName = "iOS"
        snap.osVersion = "26.2"
        snap.appVersion = "1.0"
        snap.appBuild = "7"
        snap.locale = "en-US"
        snap.timezone = "America/Los_Angeles"
        snap.vendorId = "00000000-0000-4000-8000-00000000f00d"
        snap.pushEnvironment = .sandbox
        return snap
    }()
    private var perm = PermissionSnapshot(status: .notDetermined)
    private(set) var registrations = 0
    private(set) var badge: Int?

    var snapshot: DeviceSnapshot {
        get { lock.withLock { snap } }
        set { lock.withLock { snap = newValue } }
    }

    var permissionState: PermissionSnapshot {
        get { lock.withLock { perm } }
        set { lock.withLock { perm = newValue } }
    }

    func device() async -> DeviceSnapshot { snapshot }
    func permission() async -> PermissionSnapshot { permissionState }

    func requestPermission(provisional: Bool) async throws -> PermissionSnapshot {
        permissionState = PermissionSnapshot(status: provisional ? .provisional : .authorized, settings: ["alert": .enabled])
        return permissionState
    }

    func registerForRemoteNotifications() async { lock.withLock { registrations += 1 } }
    func setBadge(_ count: Int) async { lock.withLock { badge = count } }
}

/// SNS as the device API behaves: creates installs, checks tokens, records
/// calls, and refuses with sns-api's messages.
final class FakeSNS: SDKTransport, @unchecked Sendable {
    struct Call {
        var method: String
        var creds: SDKCredentials
        var message: Any
    }

    private let lock = NSLock()
    private var installs: [String: String] = [:] // install id -> token
    private var tokenSeq = 0
    private(set) var calls: [Call] = []
    /// Fails the next calls with this error.
    var failures: [SDKError] = []
    /// The app ids SNS knows.
    var apps: Set<String> = ["sns_test_app"]
    /// Every new install id is refused as already known.
    var everyIdKnown = false
    /// Identify refuses the identity token.
    var refuseIdentity = false
    /// Refusals carry their reason code, as sns-api does since APL-759.
    /// false: message text only, like the sns-api builds before it.
    var sendReasons = true

    private func refusal(_ message: String, _ reason: RefusalReason) -> SDKError {
        .unauthenticated(message, reason: sendReasons ? reason : nil)
    }

    static let msgUnknownApp = "unknown app id in X-SNS-App"
    static let msgKnown = "this install_id already exists and can't be claimed without its install token: start a new install id"
    static let msgBadToken = "invalid install token: start a new install id"

    func knownInstall(_ id: String) { lock.withLock { installs[id] = "sni_test_other" } }
    func seed(_ id: String, token: String) { lock.withLock { installs[id] = token } }

    func calls(_ method: String) -> [Call] { lock.withLock { calls.filter { $0.method == method } } }

    private func record(_ method: String, _ creds: SDKCredentials, _ message: Any) throws {
        try lock.withLock {
            calls.append(Call(method: method, creds: creds, message: message))
            if !failures.isEmpty {
                throw failures.removeFirst()
            }
        }
    }

    /// The device API's credential rule: the token must be the install's.
    private func check(_ installId: String, _ creds: SDKCredentials) throws {
        try lock.withLock {
            guard let token = creds.installToken, installs[installId] == token else {
                throw refusal(Self.msgBadToken, .installTokenInvalid)
            }
        }
    }

    func reportState(_ req: Sns_V1_ReportStateRequest, _ creds: SDKCredentials) async throws
        -> Sns_V1_ReportStateResponse {
        try record("ReportState", creds, req)
        var res = Sns_V1_ReportStateResponse()
        let existing = lock.withLock { installs[req.installID] }
        if creds.installToken == nil {
            guard apps.contains(creds.appId) else { throw refusal(Self.msgUnknownApp, .appUnknown) }
            guard existing == nil, !everyIdKnown else { throw refusal(Self.msgKnown, .installExists) }
            let token: String = lock.withLock {
                tokenSeq += 1
                let token = "sni_test_\(tokenSeq)"
                installs[req.installID] = token
                return token
            }
            res.installToken = token
        } else {
            try check(req.installID, creds)
        }
        res.deviceID = "dev-1"
        return res
    }

    func upsertSubscription(_ req: Sns_V1_UpsertSubscriptionRequest, _ creds: SDKCredentials) async throws
        -> Sns_V1_UpsertSubscriptionResponse {
        try record("UpsertSubscription", creds, req)
        try check(req.installID, creds)
        return Sns_V1_UpsertSubscriptionResponse()
    }

    func identify(_ req: Sns_V1_IdentifyRequest, _ creds: SDKCredentials) async throws {
        try record("Identify", creds, req)
        try check(req.installID, creds)
        if refuseIdentity {
            throw refusal("identity token refused: expired", .identityTokenRefused)
        }
    }

    func logout(_ req: Sns_V1_LogoutRequest, _ creds: SDKCredentials) async throws {
        try record("Logout", creds, req)
        try check(req.installID, creds)
    }

    func trackEvents(_ req: Sns_V1_TrackEventsRequest, _ creds: SDKCredentials) async throws
        -> Sns_V1_TrackEventsResponse {
        try record("TrackEvents", creds, req)
        try check(req.installID, creds)
        guard req.interactions.count <= 100, req.outcomes.count <= 100 else {
            throw SDKError.rejected("at most 100 interactions and 100 outcomes per call")
        }
        let res: Sns_V1_TrackEventsResponse = lock.withLock {
            var res = Sns_V1_TrackEventsResponse()
            func tally(_ list: String, _ index: Int, _ id: String, refused: String?) {
                if let refused {
                    var rejection = Sns_V1_TrackEventsRejection()
                    rejection.list = list
                    rejection.index = Int32(index)
                    rejection.reason = refused
                    res.rejected.append(rejection)
                } else if storedEvents.insert(id).inserted {
                    res.accepted += 1
                } else {
                    res.duplicates += 1
                }
            }
            for (index, event) in req.interactions.enumerated() {
                let foreign = foreignDeliveries.contains(event.deliveryID)
                tally("interactions", index, event.id,
                      refused: foreign ? "delivery_id is not a delivery to this install" : nil)
            }
            for (index, event) in req.outcomes.enumerated() {
                tally("outcomes", index, event.id, refused: nil)
            }
            return res
        }
        if loseResponse {
            loseResponse = false
            throw SDKError.unavailable("the response was lost")
        }
        return res
    }

    /// The next TrackEvents is recorded but its answer never arrives.
    var loseResponse = false

    /// TrackEvents: event ids SNS recorded, delivery ids that aren't this
    /// install's.
    private(set) var storedEvents: Set<String> = []
    var foreignDeliveries: Set<String> = []

    /// Every event sent in TrackEvents, in order.
    var sentInteractions: [Sns_V1_InteractionEvent] {
        calls("TrackEvents").flatMap { ($0.message as? Sns_V1_TrackEventsRequest)?.interactions ?? [] }
    }

    var sentOutcomes: [Sns_V1_OutcomeEvent] {
        calls("TrackEvents").flatMap { ($0.message as? Sns_V1_TrackEventsRequest)?.outcomes ?? [] }
    }

    func resetBadge(_ req: Sns_V1_ResetBadgeRequest, _ creds: SDKCredentials) async throws {
        try record("ResetBadge", creds, req)
        try check(req.installID, creds)
    }
}

/// A core wired to fakes, and a log that keeps every line.
struct Harness {
    let sns = FakeSNS()
    let secure: MemorySecureStore
    let store: MemoryStore
    let clock = FakeClock()
    let device = FakeDevice()
    let lines = LogLines()
    let scheduler = ManualScheduler()
    let queue: EventQueue
    let core: SNSCore

    /// `queueDirectory` defaults to a fresh temporary directory; tests that
    /// queue events remove it (`EventTests.harness`).
    init(secure: MemorySecureStore = MemorySecureStore(), store: MemoryStore = MemoryStore(),
         appId: String = "sns_test_app", queueDirectory: URL? = nil) {
        self.secure = secure
        self.store = store
        let lines = self.lines
        queue = EventQueue(directory: queueDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("sns-swift-tests-" + UUID().uuidString, isDirectory: true))
        core = SNSCore(.init(appId: appId, transport: sns, secure: secure, store: store, clock: clock,
                             environment: device, log: SNSLog { _, line in lines.append(line) },
                             sdkVersion: "0.1.0-test", queue: queue, scheduler: scheduler))
    }
}

/// Keeps scheduled work for the test to run.
final class ManualScheduler: FlushScheduler, @unchecked Sendable {
    private let lock = NSLock()
    private var work: [(delay: TimeInterval, run: @Sendable () async -> Void)] = []

    func schedule(after seconds: TimeInterval, _ run: @escaping @Sendable () async -> Void) {
        lock.withLock { work.append((seconds, run)) }
    }

    var delays: [TimeInterval] { lock.withLock { work.map(\.delay) } }

    /// Runs the oldest scheduled work; false when there is none.
    @discardableResult
    func runNext() async -> Bool {
        let next: (@Sendable () async -> Void)? = lock.withLock { work.isEmpty ? nil : work.removeFirst().run }
        guard let next else { return false }
        await next()
        return true
    }
}

final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}
