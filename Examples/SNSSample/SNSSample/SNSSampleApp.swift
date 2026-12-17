import SNS
import SwiftUI
import UIKit
import UserNotifications

@main
struct SNSSampleApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView(configured: AppDelegate.appId != nil)
        }
    }
}

/// The SNS setup an app needs: configure, the notification delegate, and
/// the APNs token.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static let appGroup = "group.cloud.appleby.sns.sample"

    /// `SNSAppID` in Info.plist; nil while it is empty.
    static var appId: String? {
        (Bundle.main.object(forInfoDictionaryKey: "SNSAppID") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        guard let appId = Self.appId else {
            return true // runs without SNS until SNSAppID is set
        }
        SNS.configure(appId: appId, options: SNSOptions(appGroup: Self.appGroup))
        // Before returning, so a launch from a notification is recorded.
        UNUserNotificationCenter.current().delegate = SNS.notificationDelegate
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        SNS.didRegisterForRemoteNotifications(deviceToken: deviceToken)
    }
}
