import Foundation
#if canImport(SNSProto)
import SNSProto // SwiftPM. CocoaPods compiles the generated code into SNS itself.
#endif

// The seams between the platform-neutral core and the OS. The iOS
// implementations live in AppleDevice.swift and Keychain.swift; tests use
// in-memory fakes, so the core runs under `swift test` on macOS.

/// Secrets: the install id and the `sni_` install token. The Keychain on
/// iOS, shared with the app's extensions through its access group, so the
/// install id survives a reinstall.
///
/// Reads tell "not there" (nil) apart from "can't tell" (a thrown
/// `SecureStoreUnavailable`, e.g. before the device's first unlock). The
/// core mints an install id only on a definite nil.
public protocol SecureStore: Sendable {
    func string(for key: String) throws -> String?
    func set(_ value: String?, for key: String) throws
}

/// The secure store can't be read or written right now (the Keychain
/// before first unlock, or another Keychain failure). `status` is the
/// OSStatus, when there is one.
public struct SecureStoreUnavailable: Error, Equatable, Sendable {
    public var status: Int32
    public init(status: Int32) { self.status = status }
}

/// Non-secret state: pending sessions, what was last reported, the
/// app-level opt-in. `UserDefaults` (the app group's when configured).
/// Unlike the Keychain it is wiped by a reinstall, which is how a reinstall
/// is detected.
public protocol KeyValueStore: Sendable {
    func data(for key: String) -> Data?
    func set(_ data: Data?, for key: String)
}

/// The time, so tests can move it.
public protocol SNSClock: Sendable {
    func now() -> Date
}

public struct SystemClock: SNSClock {
    public init() {}
    public func now() -> Date { Date() }
}

/// What the device is: collected fresh on every report.
public struct DeviceSnapshot: Equatable, Sendable {
    public var model = ""
    public var osName = ""
    public var osVersion = ""
    public var appVersion = ""
    public var appBuild = ""
    public var locale = ""
    public var timezone = ""
    /// The IDFV. Sent as `vendor_id`; SNS keeps only a salted hash.
    public var vendorId: String?
    public var pushEnvironment: PushEnvironment = .unknown

    public init() {}
}

/// The APNs environment this build registers with.
public enum PushEnvironment: Sendable, Equatable {
    case sandbox, production, unknown
}

/// The notification permission and its per-setting states.
public struct PermissionSnapshot: Equatable, Sendable, Codable {
    public enum Status: String, Codable, Sendable {
        case notDetermined, denied, authorized, provisional, ephemeral
    }
    public enum Setting: String, Codable, Sendable {
        case enabled, disabled, notSupported
    }
    public var status: Status
    /// snake_case names (`alert`, `badge`, `sound`, `lock_screen`, …).
    public var settings: [String: Setting]

    public init(status: Status, settings: [String: Setting] = [:]) {
        self.status = status
        self.settings = settings
    }
}

/// The OS: device facts, the notification permission and the badge.
public protocol DeviceEnvironment: Sendable {
    func device() async -> DeviceSnapshot
    func permission() async -> PermissionSnapshot
    /// Asks for permission; provisional asks quietly (delivered to the
    /// notification center only, no prompt).
    func requestPermission(provisional: Bool) async throws -> PermissionSnapshot
    /// Starts APNs registration; the token arrives through
    /// `SNS.didRegisterForRemoteNotifications(deviceToken:)`.
    func registerForRemoteNotifications() async
    func setBadge(_ count: Int) async
}

extension PermissionSnapshot {
    var proto: Sns_V1_Permission {
        var out = Sns_V1_Permission()
        switch status {
        case .notDetermined: out.status = .notDetermined
        case .denied: out.status = .denied
        case .authorized: out.status = .authorized
        case .provisional: out.status = .provisional
        case .ephemeral: out.status = .ephemeral
        }
        for (name, state) in settings {
            switch state {
            case .enabled: out.settings[name] = .enabled
            case .disabled: out.settings[name] = .disabled
            case .notSupported: out.settings[name] = .notSupported
            }
        }
        return out
    }
}

extension DeviceSnapshot {
    func proto(sdkVersion: String) -> Sns_V1_DeviceInfo {
        var info = Sns_V1_DeviceInfo()
        info.model = model
        info.osName = osName
        info.osVersion = osVersion
        info.appVersion = appVersion
        info.appBuild = appBuild
        info.sdkVersion = sdkVersion
        info.locale = locale
        info.timezone = timezone
        return info
    }
}

/// UserDefaults as a KeyValueStore.
public struct DefaultsStore: KeyValueStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix = "sns."

    /// The app group's defaults when `suiteName` is set (shared with the
    /// notification service extension), else the app's.
    public init(suiteName: String? = nil) {
        defaults = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    public func data(for key: String) -> Data? { defaults.data(forKey: prefix + key) }
    public func set(_ data: Data?, for key: String) { defaults.set(data, forKey: prefix + key) }
}
