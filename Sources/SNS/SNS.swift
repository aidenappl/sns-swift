import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Options for `SNS.configure`.
public struct SNSOptions: Sendable {
    /// The App Group shared with the notification service extension
    /// (`group.com.example.app`). SNS's state (and, later, its event queue
    /// and badge counter) lives in its defaults. Nil keeps it in the app's.
    public var appGroup: String?
    /// The Keychain access group shared with the extension
    /// (`<TeamID>.com.example.app.shared`), so it can read the install id and
    /// token. Nil uses the app's default group.
    public var keychainAccessGroup: String?
    /// Track foreground and background on its own (sessions and state
    /// reports). Turn off only to call `SNS.foreground()`/`background()`
    /// yourself.
    public var trackLifecycle: Bool
    /// Receives the SDK's log lines instead of the unified log. Lines never
    /// carry ids or tokens.
    public var logHandler: (@Sendable (String) -> Void)?

    public init(appGroup: String? = nil, keychainAccessGroup: String? = nil, trackLifecycle: Bool = true,
                logHandler: (@Sendable (String) -> Void)? = nil) {
        self.appGroup = appGroup
        self.keychainAccessGroup = keychainAccessGroup
        self.trackLifecycle = trackLifecycle
        self.logHandler = logHandler
    }
}

/// SNS (sns.appleby.cloud, appleby.cloud's push service; not AWS SNS).
///
/// ```swift
/// SNS.configure(appId: "<your SNS app id>")
/// ```
///
/// in `application(_:didFinishLaunchingWithOptions:)`, then forward the APNs
/// token from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`
/// to `SNS.didRegisterForRemoteNotifications(deviceToken:)`. Everything else
/// (the install, device info, permission changes, sessions) is automatic.
public enum SNS {
    /// SNS's production API.
    public static let productionURL = URL(string: "https://sns-api.appleby.cloud")!
    /// This SDK's version, reported with the device.
    public static let sdkVersion = "0.1.0"

    private static let current = Locked<SNSCore?>(nil)

    static var core: SNSCore {
        get throws {
            guard let core = current.value else {
                throw SDKError.misuse("call SNS.configure(appId:) first")
            }
            return core
        }
    }

    /// Starts the SDK: creates or resumes the install, reports the device and
    /// follows the app's lifecycle. Call once, at launch, from the app (not
    /// an extension). `baseURL` points at another SNS (staging, local).
    @available(iOSApplicationExtension, unavailable)
    public static func configure(appId: String, baseURL: URL = productionURL, options: SNSOptions = SNSOptions()) {
        let log = options.logHandler.map { handler in SNSLog { _, message in handler(message) } } ?? .system
        #if canImport(UIKit)
        let environment: DeviceEnvironment = AppleDevice(
            register: { await MainActor.run { UIApplication.shared.registerForRemoteNotifications() } },
            legacyBadge: { count in
                if #unavailable(iOS 16) {
                    await AppleDevice.setApplicationBadge(count)
                }
            }
        )
        #else
        let environment: DeviceEnvironment = HeadlessDevice()
        #endif
        let core = SNSCore(.init(
            appId: appId,
            transport: ConnectTransport(baseURL: baseURL),
            secure: KeychainStore(accessGroup: options.keychainAccessGroup),
            store: DefaultsStore(suiteName: options.appGroup),
            clock: SystemClock(),
            environment: environment,
            log: log,
            sdkVersion: sdkVersion,
            queue: EventQueue(directory: EventQueue.defaultDirectory(appGroup: options.appGroup)),
            scheduler: TaskScheduler()
        ))
        guard current.setIfNil(core) else {
            log.error("SNS.configure was called twice: the first configuration stays")
            return
        }
        Task { await core.start() }
        #if canImport(UIKit)
        if options.trackLifecycle {
            Lifecycle.observe(core)
        }
        #endif
    }

    // MARK: - Notification interactions and outcomes

    static let listeners = Listeners()

    /// Calls `listener` (on the main actor) for every notification the user
    /// opens, acts on, replies to or dismisses, and for every one shown in
    /// the foreground, once SNS's delegate (`SNS.notificationDelegate`) or
    /// `SNS.handle(_:)` sees it. Notifications that aren't SNS's are passed
    /// too, with a nil `payload`.
    @discardableResult
    public static func addNotificationListener(
        _ listener: @escaping @MainActor (SNSNotificationEvent) -> Void
    ) -> SNSListenerToken {
        listeners.add(listener)
    }

    public static func removeNotificationListener(_ token: SNSListenerToken) {
        listeners.remove(token)
    }

    /// Records an interaction and tells the listeners. SNS's delegate calls
    /// it; an app with its own `UNUserNotificationCenterDelegate` calls the
    /// `SNS.handle` helpers instead.
    static func received(_ event: SNSNotificationEvent) {
        if let core = try? core {
            Task { await core.record(event) }
        }
        Task { @MainActor in listeners.notify(event) }
    }

    /// Records an outcome: a conversion you care about (a purchase, a
    /// sign-up), attributed to the notifications that led to it. `name` is
    /// 1-128 characters; `messageId` (an SNS message id) attributes it to
    /// one message directly. Queued on the device and sent in batches.
    public static func trackOutcome(name: String, value: Double? = nil, messageId: String? = nil) async throws {
        try await core.trackOutcome(name: name, value: value, messageId: messageId)
    }

    /// Sends queued events now (they also go in the foreground, in the
    /// background and a moment after each event).
    public static func flush() async throws {
        try await core.flushEvents(force: true)
    }

    /// The install id: SNS's id for this app on this device (a UUID). It
    /// survives a reinstall.
    public static var installId: String {
        get async throws { try await core.installId() }
    }

    /// Asks for notification permission and registers for push when it is
    /// granted. `provisional` asks quietly: notifications go to the
    /// notification center only, with no prompt, until the user chooses.
    @discardableResult
    public static func requestPermission(provisional: Bool = false) async throws -> PermissionSnapshot {
        try await core.requestPermission(provisional: provisional)
    }

    /// Hands SNS the APNs device token. Call it from
    /// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    public static func didRegisterForRemoteNotifications(deviceToken: Data) {
        guard let core = try? core else { return }
        Task { await core.registerToken(deviceToken) }
    }

    /// Links this install to your user. `identityToken` is a short-lived
    /// ES256 JWT your backend signs for the user (go-sns's `IdentityToken`);
    /// its `sub` is the user's id. Call it after sign-in.
    public static func identify(identityToken: String) async throws {
        try await core.identify(identityToken: identityToken)
    }

    /// Unlinks this install from your user, at sign-out. The device stays
    /// registered for push.
    public static func logout() async throws {
        try await core.logout()
    }

    /// The app-level opt-in (your in-app "notifications" switch, separate
    /// from the OS permission). Opted out, SNS sends nothing to this install.
    public static func optIn() async throws { try await core.setOptIn(true) }
    public static func optOut() async throws { try await core.setOptIn(false) }

    /// The app-level opt-in last set; nil when never set (opted in).
    public static var isOptedIn: Bool? {
        get async throws { try await core.optedIn }
    }

    /// Clears the app icon's badge and SNS's badge counter.
    public static func resetBadge() async throws {
        try await core.resetBadge()
    }

    /// With `trackLifecycle` off: tell SNS the app came to the foreground or
    /// went to the background.
    public static func foreground() async throws { try await core.foreground() }
    public static func background() async throws { try await core.background() }
}

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    /// Changes the value under the lock and returns what `change` returns.
    func update<T>(_ change: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return change(&stored)
    }

    /// Sets the value if it is nil; reports whether it did.
    func setIfNil<Wrapped>(_ new: Wrapped) -> Bool where Value == Wrapped? {
        lock.lock()
        defer { lock.unlock() }
        guard stored == nil else { return false }
        stored = new
        return true
    }
}

/// A DeviceEnvironment for platforms without UIKit (the macOS build that
/// runs the tests): the process's facts, no notification permission.
struct HeadlessDevice: DeviceEnvironment {
    func device() async -> DeviceSnapshot {
        var snap = DeviceSnapshot()
        let version = ProcessInfo.processInfo.operatingSystemVersion
        snap.osName = "macOS"
        snap.osVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        snap.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        snap.appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        snap.locale = LocaleTag.current()
        snap.timezone = TimeZone.current.identifier
        return snap
    }

    func permission() async -> PermissionSnapshot { PermissionSnapshot(status: .notDetermined) }
    func requestPermission(provisional: Bool) async throws -> PermissionSnapshot { await permission() }
    func registerForRemoteNotifications() async {}
    func setBadge(_ count: Int) async {}
}
