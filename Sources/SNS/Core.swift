import Foundation
import SNSProto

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

    private let deps: Dependencies
    private var tail: Task<Void, Never>?

    init(_ deps: Dependencies) {
        self.deps = deps
    }

    // MARK: - The install

    /// The install id: a lowercase UUID in the Keychain, made on first use.
    /// It survives a reinstall (the Keychain does) and changes only when
    /// SNS refuses it (`resetInstall`).
    var installId: String {
        if let id = deps.secure.string(for: Key.installId) {
            return id
        }
        let id = UUID().uuidString.lowercased()
        deps.secure.set(id, for: Key.installId)
        return id
    }

    private var credentials: SDKCredentials {
        SDKCredentials(appId: deps.appId, installToken: deps.secure.string(for: Key.installToken))
    }

    /// Starts over with a new install id: SNS refused the old one (its token
    /// was lost, or the install is gone). Whatever SNS knew about the old
    /// install (push subscription, user link) must be sent again.
    private func resetInstall() {
        deps.log.info("install refused by SNS: starting a new install")
        deps.secure.set(nil, for: Key.installToken)
        deps.secure.set(UUID().uuidString.lowercased(), for: Key.installId)
        deps.store.set(nil, for: Key.reported)
        deps.store.set(nil, for: Key.pushSent)
    }

    /// Runs op after every earlier one finished, in order.
    private func serial<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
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
            if deps.secure.string(for: Key.installId) != nil {
                deps.log.info("reinstall detected: keeping the install id")
            }
            deps.store.set(nil, for: Key.pushSent)
            deps.store.set(Data([1]), for: Key.launched)
        }
        deps.store.set(nil, for: Key.openSession)
        await report(force: true)
        let status = await deps.environment.permission().status
        if [.authorized, .provisional, .ephemeral].contains(status) {
            await deps.environment.registerForRemoteNotifications()
        }
    }

    /// The app came to the foreground: a session starts, and the state is
    /// reported if it changed (settings may have changed meanwhile).
    func foreground() async {
        if load(OpenSession.self, Key.openSession) == nil {
            let now = deps.clock.now()
            save(OpenSession(id: UUIDv7.string(at: now), startedAt: now), Key.openSession)
        }
        await report(force: false)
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
    }

    // MARK: - State

    /// Sends ReportState: device info, permission, finished sessions. Skipped
    /// when nothing changed since the last report (unless forced). Creates
    /// the install when it has no token yet.
    func report(force: Bool) async {
        _ = try? await serial { [self] in try await self.reportNow(force: force) }
    }

    private func reportNow(force: Bool) async throws {
        let device = await deps.environment.device()
        let permission = await deps.environment.permission()
        let now = deps.clock.now()
        let sessions = (load([PendingSession].self, Key.pendingSessions) ?? [])
            .filter { now.timeIntervalSince($0.startedAt) <= Self.sessionMaxAge }
        let batch = Array(sessions.prefix(Self.sessionsPerReport))
        let fingerprint = Reported(device: Fingerprint(device), permission: permission)
        if !force, batch.isEmpty, credentials.installToken != nil,
           load(Reported.self, Key.reported) == fingerprint {
            return
        }

        func request() -> Sns_V1_ReportStateRequest {
            var req = Sns_V1_ReportStateRequest()
            req.installID = installId
            req.platform = .ios
            req.device = device.proto(sdkVersion: deps.sdkVersion)
            req.permission = permission.proto
            req.sessions = batch.map(\.proto)
            req.vendorID = device.vendorId ?? ""
            return req
        }
        let res: Sns_V1_ReportStateResponse
        do {
            res = try await deps.transport.reportState(request(), credentials)
        } catch SDKError.unauthenticated {
            // An install id SNS knows but this token doesn't open (or no
            // token at all): start a new install, once.
            resetInstall()
            do {
                res = try await deps.transport.reportState(request(), credentials)
            } catch {
                deps.log.error("state report failed after a new install: \(Self.describe(error))")
                throw error
            }
        } catch {
            deps.log.error("state report failed: \(Self.describe(error))")
            throw error
        }
        if !res.installToken.isEmpty {
            deps.secure.set(res.installToken, for: Key.installToken)
            deps.log.info("install created")
        }
        save(fingerprint, Key.reported)
        let sent = Set(batch.map(\.id))
        save(sessions.filter { !sent.contains($0.id) }, Key.pendingSessions)
        // A new install has no subscription yet.
        if !res.installToken.isEmpty {
            try? await upsertNow()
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
        guard let data = deps.store.data(for: Key.pushToken), let token = String(data: data, encoding: .utf8) else {
            return
        }
        guard credentials.installToken != nil else {
            return // the install is created first (reportNow upserts after)
        }
        let environment = await deps.environment.device().pushEnvironment
        let wanted = PushSent(token: token, environment: environment.rawValue, optedIn: optedIn)
        if load(PushSent.self, Key.pushSent) == wanted {
            return
        }
        var req = Sns_V1_UpsertSubscriptionRequest()
        req.installID = installId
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
            _ = try await deps.transport.upsertSubscription(req, credentials)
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
        try await serial { [self] in
            try await self.ensureInstall()
            var req = Sns_V1_IdentifyRequest()
            req.installID = await self.installId
            req.externalID = externalId
            req.identityToken = identityToken
            try await self.deps.transport.identify(req, await self.credentials)
        }
    }

    /// Unlinks the install from its user; the device stays tracked.
    func logout() async throws {
        try await serial { [self] in
            try await self.ensureInstall()
            var req = Sns_V1_LogoutRequest()
            req.installID = await self.installId
            try await self.deps.transport.logout(req, await self.credentials)
        }
    }

    /// The install must exist before anything but ReportState.
    private func ensureInstall() async throws {
        if credentials.installToken == nil {
            try await reportNow(force: true)
        }
        if credentials.installToken == nil {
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
            guard await self.credentials.installToken != nil else { return }
            var req = Sns_V1_ResetBadgeRequest()
            req.installID = await self.installId
            try await self.deps.transport.resetBadge(req, await self.credentials)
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
        case SDKError.unauthenticated: return "unauthenticated"
        case SDKError.rejected(let msg): return "rejected: \(msg)"
        case SDKError.unavailable(let msg): return "unavailable: \(msg)"
        case SDKError.misuse(let msg): return "misuse: \(msg)"
        default: return "\(type(of: error))"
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
