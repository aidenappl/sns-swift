#if canImport(UserNotifications)
import UserNotifications

/// SNS's `UNUserNotificationCenterDelegate`. It records what happens to SNS
/// notifications (shown in the foreground, opened, a button, a text reply,
/// dismissed), tells `SNS.addNotificationListener`'s listeners, and forwards
/// every call to the app's own delegate, if any. Nothing is swizzled: the
/// app installs it, before `didFinishLaunching` returns so a launch from a
/// notification is seen.
///
/// ```swift
/// SNS.configure(appId: "<your SNS app id>")
/// UNUserNotificationCenter.current().delegate = SNS.notificationDelegate
/// SNS.notificationDelegate.forwardTo = self // optional: your own handling
/// ```
///
/// An app that keeps its own delegate calls `SNS.handle(_:)` and
/// `SNS.handle(willPresent:)` from it instead.
public final class SNSNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    /// The app's delegate: gets every call after SNS has recorded it.
    public weak var forwardTo: UNUserNotificationCenterDelegate?
    /// How a notification shows while the app is in the foreground, when
    /// `forwardTo` doesn't decide.
    public var foregroundPresentation: UNNotificationPresentationOptions = [.banner, .list, .sound, .badge]

    override init() {}

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        SNS.handle(willPresent: notification)
        let forwarded: Void? = forwardTo?.userNotificationCenter?(
            center, willPresent: notification, withCompletionHandler: completionHandler)
        if forwarded == nil {
            completionHandler(foregroundPresentation)
        }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        SNS.handle(response)
        let forwarded: Void? = forwardTo?.userNotificationCenter?(
            center, didReceive: response, withCompletionHandler: completionHandler)
        if forwarded == nil {
            completionHandler()
        }
    }

    #if os(iOS)
    public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                       openSettingsFor notification: UNNotification?) {
        forwardTo?.userNotificationCenter?(center, openSettingsFor: notification)
    }
    #endif
}

extension SNS {
    /// SNS's notification delegate (see `SNSNotificationDelegate`).
    public static let notificationDelegate = SNSNotificationDelegate()

    /// Records a notification the user opened, acted on, replied to or
    /// dismissed. For apps with their own delegate: call it from
    /// `userNotificationCenter(_:didReceive:withCompletionHandler:)`.
    public static func handle(_ response: UNNotificationResponse) {
        let request = response.notification.request
        let kind = SNSNotificationEvent.Kind(actionIdentifier: response.actionIdentifier,
                                             userText: (response as? UNTextInputNotificationResponse)?.userText)
        received(SNSNotificationEvent(kind: kind, notificationId: request.identifier,
                                      userInfo: request.content.userInfo))
    }

    /// Records a notification shown while the app is in the foreground.
    /// For apps with their own delegate: call it from
    /// `userNotificationCenter(_:willPresent:withCompletionHandler:)`.
    public static func handle(willPresent notification: UNNotification) {
        received(SNSNotificationEvent(kind: .presentedForeground, notificationId: notification.request.identifier,
                                      userInfo: notification.request.content.userInfo))
    }
}

extension SNSNotificationEvent.Kind {
    /// A response's kind from its action identifier, and the text of a text
    /// input response.
    init(actionIdentifier: String, userText: String?) {
        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            self = .opened
        case UNNotificationDismissActionIdentifier:
            self = .dismissed
        default:
            if let userText {
                self = .textReply(actionId: actionIdentifier, text: userText)
            } else {
                self = .action(actionIdentifier)
            }
        }
    }
}
#endif
