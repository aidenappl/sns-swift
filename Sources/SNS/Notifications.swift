import Foundation

/// The SNS part of a push payload: `{"sns": {"v": 1, "m": <message id>,
/// "d": <delivery id>}}`. A notification without it (or with another `v`)
/// isn't SNS's, and nothing is recorded for it.
public struct SNSPayload: Equatable, Sendable {
    public var messageId: String?
    public var deliveryId: String

    public init?(userInfo: [AnyHashable: Any]) {
        guard let sns = userInfo["sns"] as? [String: Any],
              (sns["v"] as? NSNumber)?.intValue == 1,
              let delivery = (sns["d"] as? String).flatMap(UUID.init(uuidString:)) else {
            return nil
        }
        deliveryId = delivery.uuidString.lowercased()
        messageId = (sns["m"] as? String).flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
    }
}

/// Something the user did with an SNS notification, for the app's
/// listeners (`SNS.addNotificationListener`).
public struct SNSNotificationEvent: @unchecked Sendable {
    public enum Kind: Equatable, Sendable {
        /// Shown while the app was in the foreground.
        case presentedForeground
        /// Tapped.
        case opened
        /// A button (its action identifier).
        case action(String)
        /// A text reply. The text stays on the device: SNS records only
        /// that there was a reply.
        case textReply(actionId: String, text: String)
        /// Dismissed (only for categories with `.customDismissAction`).
        case dismissed
    }

    public let kind: Kind
    /// The notification request's identifier.
    public let notificationId: String
    /// From the payload's `sns` block; nil for a notification that isn't SNS's.
    public let payload: SNSPayload?
    /// The whole payload, for the app's own keys (deep links, …).
    public let userInfo: [AnyHashable: Any]

    public init(kind: Kind, notificationId: String, userInfo: [AnyHashable: Any]) {
        self.kind = kind
        self.notificationId = notificationId
        self.userInfo = userInfo
        payload = SNSPayload(userInfo: userInfo)
    }

    /// The interaction SNS records, if any: only for SNS notifications.
    var queued: (type: String, actionId: String?)? {
        guard payload != nil else { return nil }
        switch kind {
        case .presentedForeground: return ("presented_foreground", nil)
        case .opened: return ("opened", nil)
        case .action(let id): return ("action", id)
        case .textReply(let id, _): return ("text_reply", id)
        case .dismissed: return ("dismissed", nil)
        }
    }
}

/// Removes a listener when passed to `SNS.removeNotificationListener`.
public struct SNSListenerToken: Hashable, Sendable {
    let id: UUID
}

/// The app's notification listeners. Called on the main actor, in the
/// order they were added.
final class Listeners: @unchecked Sendable {
    typealias Listener = @MainActor (SNSNotificationEvent) -> Void

    private let lock = NSLock()
    private var listeners: [(SNSListenerToken, Listener)] = []

    func add(_ listener: @escaping Listener) -> SNSListenerToken {
        let token = SNSListenerToken(id: UUID())
        lock.withLock { listeners.append((token, listener)) }
        return token
    }

    func remove(_ token: SNSListenerToken) {
        lock.withLock { listeners.removeAll { $0.0 == token } }
    }

    @MainActor
    func notify(_ event: SNSNotificationEvent) {
        for (_, listener) in lock.withLock({ listeners }) {
            listener(event)
        }
    }
}
