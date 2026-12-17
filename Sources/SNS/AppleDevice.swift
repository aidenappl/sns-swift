#if canImport(UIKit)
import UIKit
import UserNotifications

/// The iOS DeviceEnvironment: UIDevice, the bundle, the notification
/// center. Nothing here needs the app's code.
struct AppleDevice: DeviceEnvironment {
    /// Starts APNs registration. `UIApplication.shared` is unavailable in
    /// app extensions, so `SNS.configure` (app only) hands it in.
    var register: @Sendable () async -> Void = {}
    /// Sets the app icon's badge before iOS 16, which has no
    /// `UNUserNotificationCenter.setBadgeCount`. The fallback needs
    /// `UIApplication.shared`, so `SNS.configure` (app only) hands it in too.
    var legacyBadge: @Sendable (Int) async -> Void = { _ in }

    func device() async -> DeviceSnapshot {
        var snap = DeviceSnapshot()
        snap.model = Self.modelIdentifier()
        let (osName, osVersion, vendorId) = await MainActor.run {
            let device = UIDevice.current
            return (device.userInterfaceIdiom == .pad ? "iPadOS" : "iOS", device.systemVersion,
                    device.identifierForVendor?.uuidString.lowercased())
        }
        snap.osName = osName
        snap.osVersion = osVersion
        snap.vendorId = vendorId
        snap.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        snap.appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        snap.locale = LocaleTag.current()
        snap.timezone = TimeZone.current.identifier
        snap.pushEnvironment = Self.pushEnvironment
        return snap
    }

    /// The hardware model, e.g. "iPhone17,1" ("arm64" in the simulator,
    /// where the simulated model is used instead).
    static func modelIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return simulated
        }
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// The APNs environment the build registers with: its provisioning
    /// profile's `aps-environment`. App Store and TestFlight builds carry no
    /// profile and use production; the simulator uses sandbox.
    static let pushEnvironment: PushEnvironment = {
        #if targetEnvironment(simulator)
        return .sandbox
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url) else {
            return .production
        }
        let text = String(decoding: raw, as: UTF8.self)
        guard let start = text.range(of: "<?xml"), let end = text.range(of: "</plist>"),
              let plist = try? PropertyListSerialization.propertyList(
                  from: Data(text[start.lowerBound..<end.upperBound].utf8), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let aps = entitlements["aps-environment"] as? String else {
            return .unknown
        }
        return aps == "development" ? .sandbox : .production
        #endif
    }()

    func permission() async -> PermissionSnapshot {
        Self.snapshot(await UNUserNotificationCenter.current().notificationSettings())
    }

    func requestPermission(provisional: Bool) async throws -> PermissionSnapshot {
        var options: UNAuthorizationOptions = [.alert, .badge, .sound]
        if provisional {
            options.insert(.provisional)
        }
        _ = try await UNUserNotificationCenter.current().requestAuthorization(options: options)
        return await permission()
    }

    func registerForRemoteNotifications() async {
        await register()
    }

    func setBadge(_ count: Int) async {
        if #available(iOS 16, *) {
            try? await UNUserNotificationCenter.current().setBadgeCount(count)
        } else {
            await legacyBadge(count)
        }
    }

    /// The iOS 15 badge: `applicationIconBadgeNumber`, deprecated since iOS
    /// 17 and never reached there (`setBadge` uses `setBadgeCount` from 16).
    @available(iOS, introduced: 15, deprecated: 16, message: "iOS 15 only: use setBadgeCount")
    @available(iOSApplicationExtension, unavailable)
    @MainActor
    static func setApplicationBadge(_ count: Int) {
        UIApplication.shared.applicationIconBadgeNumber = count
    }

    static func snapshot(_ settings: UNNotificationSettings) -> PermissionSnapshot {
        let status: PermissionSnapshot.Status
        switch settings.authorizationStatus {
        case .denied: status = .denied
        case .authorized: status = .authorized
        case .provisional: status = .provisional
        case .ephemeral: status = .ephemeral
        default: status = .notDetermined
        }
        func state(_ setting: UNNotificationSetting) -> PermissionSnapshot.Setting {
            switch setting {
            case .enabled: return .enabled
            case .disabled: return .disabled
            default: return .notSupported
            }
        }
        var out: [String: PermissionSnapshot.Setting] = [
            "alert": state(settings.alertSetting),
            "badge": state(settings.badgeSetting),
            "sound": state(settings.soundSetting),
            "lock_screen": state(settings.lockScreenSetting),
            "notification_center": state(settings.notificationCenterSetting),
            "car_play": state(settings.carPlaySetting),
            "critical_alert": state(settings.criticalAlertSetting),
            "announcement": state(settings.announcementSetting),
            "time_sensitive": state(settings.timeSensitiveSetting),
            "scheduled_delivery": state(settings.scheduledDeliverySetting),
            "direct_messages": state(settings.directMessagesSetting),
        ]
        out["provides_app_settings"] = settings.providesAppNotificationSettings ? .enabled : .disabled
        return PermissionSnapshot(status: status, settings: out)
    }
}

/// Follows the app's foreground and background: sessions and state
/// reports, with a background task so the last report can finish.
@available(iOSApplicationExtension, unavailable)
enum Lifecycle {
    static func observe(_ core: SNSCore) {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { await core.foreground() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let task = BackgroundTask()
                Task {
                    await core.background()
                    task.end()
                }
            }
        }
    }
}

/// A UIKit background task, ended once: by the work or by expiry.
@MainActor
@available(iOSApplicationExtension, unavailable)
final class BackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "SNS state") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif
