import Foundation
#if canImport(SNSProto)
import SNSProto // SwiftPM. CocoaPods compiles the generated code into SNS itself.
#endif

/// The platform-neutral SDK: the install, state reports, sessions, the push
/// subscription, identity and the badge. Everything it touches goes through
/// the protocols in Platform.swift, so it runs under `swift test` on macOS.
///
/// Calls that reach SNS run one at a time, in order (`serial`), so two
/// launches of work can't both create an install.
actor SNSCore {
    struct Dependencies {
        var appId: String
        var transport: SDKTransport
        var secure: SecureStore
        var store: KeyValueStore
        var clock: SNSClock
        var environment: DeviceEnvironment
        var log: SNSLog
        var sdkVersion: String
        var queue: EventQueue
        var scheduler: FlushScheduler
    }

    // Keychain keys (secure) and defaults keys (store).
    enum Key {
        static let installId = "install_id"
        static let installToken = "install_token"
        static let launched = "launched"
        static let openSession = "open_session"
        static let pendingSessions = "pending_sessions"
        static let reported = "reported"
        static let pushToken = "push_token"
        static let pushSent = "push_sent"
        static let optedIn = "opted_in"
        static let badge = "badge"
    }

    /// SNS keeps sessions up to this old, and at most this many a report.
    static let sessionMaxAge: TimeInterval = 7 * 24 * 3600
    static let sessionsPerReport = 100
    static let sessionMaxSeconds: Int64 = 86_400

    let deps: Dependencies
    private var tail: Task<Void, Never>?
    /// The install was reset in this process: never twice, so a refusal that
    /// a new install doesn't cure can't churn install ids.
    private var resetThisProcess = false
    /// SNS doesn't know the configured app id: nothing more is sent.
    private(set) var appUnknown = false
    /// The event queue's flush state (CoreEvents.swift).
    var flushFailures = 0
    var retryAt: Date?
    var flushScheduled = false

    init(_ deps: Dependencies) {
        self.deps = deps
    }

    // MARK: - The install

    private func readSecure(_ key: String) throws -> String? {
        do {
            return try deps.secure.string(for: key)
        } catch {
            throw SDKError.keychainUnavailable
        }
    }

    private func writeSecure(_ value: String?, _ key: String) throws {
        do {
            try deps.secure.set(value, for: key)
        } catch {
            throw SDKError.keychainUnavailable
        }
    }

    /// The install id: a lowercase UUID in the Keychain, made on first use.
    /// It survives a reinstall (the Keychain does) and changes only when
    /// SNS refuses it (`refused`). Minted only when the Keychain says there
    /// is none: an unreadable Keychain (before first unlock) throws
    /// `keychainUnavailable` instead, so a locked launch can't orphan the
    /// real install.
    func installId() throws -> String {
        if let id = try readSecure(Key.installId) {
            return id
        }
        let id = UUID().uuidString.lowercased()
        try writeSecure(id, Key.installId)
        return id
    }

    func credentials() throws -> SDKCredentials {
        SDKCredentials(appId: deps.appId, installToken: try readSecure(Key.installToken))
    }

    /// SNS refused a call's credentials with `message` and, from sns-api
    /// versions that send one, `reason` (APL-759). Decides whether the
    /// install starts over (true: the caller may retry once):
    ///
    /// - an unknown app id: a configuration error. Logged once, and nothing
    ///   more is sent in this process;
    /// - an install id SNS already knows (no token sent), or a refused
    ///   install credential (the token unknown, not an `sni_` one, or not
    ///   this install's or app's): a new install id, at most once per
    ///   process;
    /// - a refused identity token, or anything else: not the install's
    ///   fault, so no reset.
    ///
    /// The code decides when there is one, and a code this SDK doesn't know
    /// never resets. Without one (an older sns-api) the message text does.
    func refused(_ message: String, reason: RefusalReason? = nil, hadToken: Bool) -> Bool {
        let (unknownApp, installRefused) = Self.classify(message, reason: reason, hadToken: hadToken)
        if unknownApp {
            if !appUnknown {
                deps.log.error("SNS doesn't know this app id: check SNS.configure(appId:). Nothing is sent until it is fixed")
            }
            appUnknown = true
            return false
        }
        guard installRefused else {
            return false
        }
        guard !resetThisProcess else {
            deps.log.error("install refused again: no new install until the next launch")
            return false
        }
        resetThisProcess = true
        do {
            deps.log.info("install refused by SNS: starting a new install")
            try writeSecure(nil, Key.installToken)
            try writeSecure(UUID().uuidString.lowercased(), Key.installId)
        } catch {
            return false
        }
        // Whatever SNS knew about the old install must be sent again.
        deps.store.set(nil, for: Key.reported)
        deps.store.set(nil, for: Key.pushSent)
        return true
    }

    /// Runs op after every earlier one finished, in order.
    func serial<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task {
            _ = await previous?.value
            return try await operation()
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }

    // MARK: - Lifecycle

    /// At launch: detects a reinstall, drops a session the last process
    /// never ended, reports the state and re-registers for push when
    /// permitted (Apple's guidance: every launch).
    func start() async {
        if deps.store.data(for: Key.launched) == nil {
            // Defaults are wiped by a reinstall; the Keychain is not. The
            // same install id reports again, which SNS records as a
            // reinstall. The push token is new after a reinstall: send it.
            if case .some(.some) = try? deps.secure.string(for: Key.installId) {
                deps.log.info("reinstall detected: keeping the install id")
            }
            deps.store.set(nil, for: Key.pushSent)
            deps.store.set(Data([1]), for: Key.launched)
        }
        deps.store.set(nil, for: Key.openSession)
        await report(force: true)
        await flushEvents(force: true)
        let status = await deps.environment.permission().status
        if [.authorized, .provisional, .ephemeral].contains(status) {
            await deps.environment.registerForRemoteNotifications()
        }
    }

    /// The app came to the foreground: a session starts, and the state is
    /// reported if it changed (settings may have changed meanwhile). A push
    /// subscription that couldn't be sent earlier (a locked Keychain) goes
    /// now.
    func foreground() async {
        if load(OpenSession.self, Key.openSession) == nil {
            let now = deps.clock.now()
            save(OpenSession(id: UUIDv7.string(at: now), startedAt: now), Key.openSession)
        }
        await report(force: false)
        _ = try? await serial { [self] in try await self.upsertNow() }
        await flushEvents(force: true)
    }

    /// The app went to the background: the session ends and is reported.
    func background() async {
        if let open = load(OpenSession.self, Key.openSession) {
            let seconds = Int64(deps.clock.now().timeIntervalSince(open.startedAt).rounded())
            var pending = load([PendingSession].self, Key.pendingSessions) ?? []
            pending.append(PendingSession(id: open.id, startedAt: open.startedAt,
                                          seconds: min(max(seconds, 0), Self.sessionMaxSeconds)))
            save(pending, Key.pendingSessions)
            deps.store.set(nil, for: Key.openSession)
        }
        await report(force: false)
        await flushEvents(force: true)
    }

    // MARK: - State

    /// Sends ReportState: device info, permission, finished sessions. Skipped
    /// when nothing changed since the last report (unless forced). Creates
    /// the install when it has no token yet.
    func report(force: Bool) async {
        _ = try? await serial { [self] in try await self.reportNow(force: force) }
    }

    func reportNow(force: Bool) async throws {
        if appUnknown {
            throw SDKError.unknownApp
        }
        let creds: SDKCredentials
        do {
            _ = try installId()
            creds = try credentials()
        } catch {
            deps.log.info("Keychain unavailable (before first unlock?): the state report waits for the next foreground")
            throw error
        }
        let device = await deps.environment.device()
        let permission = await deps.environment.permission()
        let now = deps.clock.now()
        let sessions = (load([PendingSession].self, Key.pendingSessions) ?? [])
            .filter { now.timeIntervalSince($0.startedAt) <= Self.sessionMaxAge }
        let batch = Array(sessions.prefix(Self.sessionsPerReport))
        let fingerprint = Reported(device: Fingerprint(device), permission: permission)
        if !force, batch.isEmpty, creds.installToken != nil,
           load(Reported.self, Key.reported) == fingerprint {
            return
        }

        func send(_ creds: SDKCredentials) async throws -> Sns_V1_ReportStateResponse {
            var req = Sns_V1_ReportStateRequest()
            req.installID = try installId()
            req.platform = .ios
            req.device = device.proto(sdkVersion: deps.sdkVersion)
            req.permission = permission.proto
            req.sessions = batch.map(\.proto)
            req.vendorID = device.vendorId ?? ""
            return try await deps.transport.reportState(req, creds)
        }
        let res: Sns_V1_ReportStateResponse
        do {
            res = try await send(creds)
        } catch SDKError.unauthenticated(let message, let reason) {
            guard refused(message, reason: reason, hadToken: creds.installToken != nil) else {
                if appUnknown { throw SDKError.unknownApp }
                deps.log.error("state report refused: \(message)")
                throw SDKError.unauthenticated(message, reason: reason)
            }
            do {
                res = try await send(try credentials())
            } catch {
                if case SDKError.unauthenticated(let again, let reason) = error {
                    _ = refused(again, reason: reason, hadToken: false)
                }
                deps.log.error("state report failed after a new install: \(Self.describe(error))")
                throw error
            }
        } catch {
            deps.log.error("state report failed: \(Self.describe(error))")
            throw error
        }
        if !res.installToken.isEmpty {
            do {
                try writeSecure(res.installToken, Key.installToken)
            } catch {
                deps.log.error("install created but its token couldn't be stored in the Keychain")
                throw error
            }
            deps.log.info("install created")
        }
        save(fingerprint, Key.reported)
        let sent = Set(batch.map(\.id))
        save(sessions.filter { !sent.contains($0.id) }, Key.pendingSessions)
        // A new install has no subscription yet, and events may be waiting.
        if !res.installToken.isEmpty {
            try? await upsertNow()
            await flushNow(force: true)
        }
    }

    // MARK: - Permission and push

    /// Asks for notification permission (provisional: quietly), reports the
    /// result and registers for push when granted.
    func requestPermission(provisional: Bool) async throws -> PermissionSnapshot {
        let result = try await deps.environment.requestPermission(provisional: provisional)
        await report(force: true)
        if [.authorized, .provisional, .ephemeral].contains(result.status) {
            await deps.environment.registerForRemoteNotifications()
        }
        return result
    }

    /// The APNs device token arrived (every launch, after registering).
    func registerToken(_ token: Data) async {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        deps.store.set(Data(hex.utf8), for: Key.pushToken)
        _ = try? await serial { [self] in try await self.upsertNow() }
    }

    /// The app-level opt-in: false stops SNS sending to this install while
    /// it keeps the permission and token. Remembered, and sent with the
    /// token when there is none yet.
    func setOptIn(_ optedIn: Bool) async throws {
        save(optedIn, Key.optedIn)
        try await serial { [self] in try await self.upsertNow() }
    }

    var optedIn: Bool? { load(Bool.self, Key.optedIn) }

    /// UpsertSubscription when the token, environment or opt-in changed
    /// since the last one SNS accepted.
    private func upsertNow() async throws {
        if appUnknown {
            throw SDKError.unknownApp
        }
        guard let data = deps.store.data(for: Key.pushToken), let token = String(data: data, encoding: .utf8) else {
            return
        }
        let creds = try credentials()
        guard creds.installToken != nil else {
            return // the install is created first (reportNow upserts after)
        }
        let environment = await deps.environment.device().pushEnvironment
        let wanted = PushSent(token: token, environment: environment.rawValue, optedIn: optedIn)
        if load(PushSent.self, Key.pushSent) == wanted {
            return
        }
        var req = Sns_V1_UpsertSubscriptionRequest()
        req.installID = try installId()
        req.token = token
        req.platform = .ios
        req.tokenKind = .apnsDevice
        switch environment {
        case .sandbox: req.environment = .sandbox
        case .production: req.environment = .production
        case .unknown: break
        }
        if let optedIn = wanted.optedIn {
            req.optedIn = optedIn
        }
        do {
            _ = try await deps.transport.upsertSubscription(req, creds)
        } catch SDKError.unauthenticated(let message, let reason) {
            deps.log.error("push registration refused: \(message)")
            if refused(message, reason: reason, hadToken: true) {
                // A new install, then its subscription (reportNow upserts).
                try await reportNow(force: true)
                return
            }
            throw SDKError.unauthenticated(message, reason: reason)
        } catch {
            deps.log.error("push registration failed: \(Self.describe(error))")
            throw error
        }
        save(wanted, Key.pushSent)
    }

    // MARK: - Identity

    /// Links the install to the app's user. The identity token (an ES256
    /// JWT from the app's backend, single use) names the user in `sub`.
    func identify(identityToken: String) async throws {
        guard let externalId = IdentityToken.subject(of: identityToken) else {
            throw SDKError.misuse("the identity token is not a JWT with a sub claim")
        }
        try await authed { core, installId, creds in
            var req = Sns_V1_IdentifyRequest()
            req.installID = installId
            req.externalID = externalId
            req.identityToken = identityToken
            try await core.deps.transport.identify(req, creds)
        }
    }

    /// Unlinks the install from its user; the device stays tracked.
    func logout() async throws {
        try await authed { core, installId, creds in
            var req = Sns_V1_LogoutRequest()
            req.installID = installId
            try await core.deps.transport.logout(req, creds)
        }
    }

    /// A call that needs the install's token, in order with the others: the
    /// install is created first if needed. A refused install token starts a
    /// new install (once) and the error is thrown, for the app to retry.
    private func authed(_ call: @escaping AuthedCall) async throws {
        try await serial { [self] in try await self.authedNow(call) }
    }

    typealias AuthedCall = @Sendable (SNSCore, String, SDKCredentials) async throws -> Void

    private func authedNow(_ call: AuthedCall) async throws {
        try await ensureInstall()
        let installId = try installId()
        let creds = try credentials()
        do {
            try await call(self, installId, creds)
        } catch SDKError.unauthenticated(let message, let reason) {
            if refused(message, reason: reason, hadToken: true) {
                try? await reportNow(force: true)
            }
            throw SDKError.unauthenticated(message, reason: reason)
        }
    }

    /// The install must exist before anything but ReportState.
    private func ensureInstall() async throws {
        if appUnknown {
            throw SDKError.unknownApp
        }
        if try credentials().installToken == nil {
            try await reportNow(force: true)
        }
        if try credentials().installToken == nil {
            throw SDKError.unavailable("the install is not registered yet")
        }
    }

    // MARK: - Badge

    /// Clears the app icon's badge, the on-device counter the notification
    /// service extension increments, and SNS's counter.
    func resetBadge() async {
        await deps.environment.setBadge(0)
        save(0, Key.badge)
        _ = try? await serial { [self] in
            guard !(await self.appUnknown), try await self.credentials().installToken != nil else { return }
            try await self.authedNow { core, installId, creds in
                var req = Sns_V1_ResetBadgeRequest()
                req.installID = installId
                try await core.deps.transport.resetBadge(req, creds)
            }
        }
    }

    // MARK: - Persistence

    private func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        deps.store.data(for: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        deps.store.set(try? JSONEncoder().encode(value), for: key)
    }

    /// An error for the log: its kind and SNS's message, which never holds
    /// a credential or an id.
    static func describe(_ error: Error) -> String {
        switch error {
        case SDKError.unauthenticated(let msg, let reason?): return "unauthenticated (\(reason)): \(msg)"
        case SDKError.unauthenticated(let msg, nil): return "unauthenticated: \(msg)"
        case SDKError.keychainUnavailable: return "Keychain unavailable"
        case SDKError.unknownApp: return "unknown app id"
        case SDKError.rejected(let msg): return "rejected: \(msg)"
        case SDKError.unavailable(let msg): return "unavailable: \(msg)"
        case SDKError.misuse(let msg): return "misuse: \(msg)"
        default: return "\(type(of: error))"
        }
    }
}

extension SNSCore {
    /// What a refusal means for the install (`refused`): by its code when
    /// SNS sent one, else by sns-swift#3's message rules. A code this SDK
    /// doesn't know is neither.
    static func classify(_ message: String, reason: RefusalReason?,
                         hadToken: Bool) -> (unknownApp: Bool, installRefused: Bool) {
        guard let reason else {
            let unknownApp = !hadToken && message.contains("unknown app id")
            let installRefused = !unknownApp &&
                (hadToken ? !message.hasPrefix("identity token refused") : message.contains("already exists"))
            return (unknownApp, installRefused)
        }
        switch reason {
        case .appUnknown:
            return (true, false)
        case .installExists:
            return (false, !hadToken)
        case .installTokenInvalid, .installMismatch, .appMismatch, .credentialsRequired:
            return (false, hadToken)
        default:
            return (false, false)
        }
    }
}

// MARK: - Stored state

struct OpenSession: Codable {
    var id: String
    var startedAt: Date
}

struct PendingSession: Codable, Equatable {
    var id: String
    var startedAt: Date
    var seconds: Int64

    var proto: Sns_V1_Session {
        var session = Sns_V1_Session()
        session.id = id
        session.startedAt = .init(date: startedAt)
        session.durationSeconds = seconds
        return session
    }
}

/// What the last report said, to skip unchanged ones.
struct Reported: Codable, Equatable {
    var device: Fingerprint
    var permission: PermissionSnapshot
}

struct Fingerprint: Codable, Equatable {
    var values: [String]

    init(_ device: DeviceSnapshot) {
        // Never the vendor id itself: it would sit in the app's defaults.
        values = [device.model, device.osName, device.osVersion, device.appVersion, device.appBuild, device.locale,
                  device.timezone, device.vendorId == nil ? "" : "vendor"]
    }
}

struct PushSent: Codable, Equatable {
    var token: String
    var environment: String
    var optedIn: Bool?
}

extension PushEnvironment {
    var rawValue: String {
        switch self {
        case .sandbox: return "sandbox"
        case .production: return "production"
        case .unknown: return "unknown"
        }
    }
}
