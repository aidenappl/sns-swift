import Foundation

/// The SNS part of a push payload, as sns-api's `render.snsBody` writes it:
///
/// ```json
/// {"sns": {"v": 1, "m": "<message id>", "d": "<delivery id>",
///          "url": "app://…", "media": {"type": "image", "url": "https://…"},
///          "actions": [{"id": "like", "title": "Like", "type": "default", "url": "…"}],
///          "badge_inc": 1, "data": {…},
///          "sender": {"id": "…", "display_name": "…", "avatar_url": "https://…"}}}
/// ```
///
/// A notification without it (or with another `v`, or no UUID `d`) isn't
/// SNS's: nothing is recorded or changed for it. Malformed optional parts
/// are left out rather than failing the whole payload.
public struct SNSPayload: Equatable, Sendable {
    public struct Media: Equatable, Sendable {
        /// `image`, `gif`, `audio` or `video`.
        public var type: String
        public var url: URL
    }

    public struct Action: Equatable, Sendable {
        public var id: String
        public var title: String
        /// `default`, `destructive`, `text_input` or `auth_required`.
        public var type: String
        public var url: URL?
    }

    /// Who a conversation-style notification is from (sns-proto's `Sender`).
    public struct Sender: Equatable, Sendable {
        public var id: String
        public var displayName: String
        public var avatarURL: URL?

        public init(id: String, displayName: String, avatarURL: URL? = nil) {
            self.id = id
            self.displayName = displayName
            self.avatarURL = avatarURL
        }
    }

    public var messageId: String?
    public var deliveryId: String
    /// Opens when the notification is tapped.
    public var url: URL?
    public var media: Media?
    /// At most `SNSPayload.maxActions`, in order.
    public var actions: [Action] = []
    public var badgeIncrement: Int?
    public var sender: Sender?

    /// sns-api's `MaxActions`, and what a notification can show.
    public static let maxActions = 3

    public init?(userInfo: [AnyHashable: Any]) {
        guard let sns = userInfo["sns"] as? [String: Any],
              (sns["v"] as? NSNumber)?.intValue == 1,
              let delivery = (sns["d"] as? String).flatMap(UUID.init(uuidString:)) else {
            return nil
        }
        deliveryId = delivery.uuidString.lowercased()
        messageId = (sns["m"] as? String).flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
        url = (sns["url"] as? String).flatMap(URL.init(string:))
        if let media = sns["media"] as? [String: Any], let type = media["type"] as? String,
           let url = (media["url"] as? String).flatMap(URL.init(string:)) {
            self.media = Media(type: type, url: url)
        }
        for raw in (sns["actions"] as? [[String: Any]] ?? []).prefix(Self.maxActions) {
            guard let id = raw["id"] as? String, !id.isEmpty, let title = raw["title"] as? String, !title.isEmpty else {
                continue
            }
            actions.append(Action(id: id, title: title, type: raw["type"] as? String ?? "default",
                                  url: (raw["url"] as? String).flatMap(URL.init(string:))))
        }
        badgeIncrement = (sns["badge_inc"] as? NSNumber)?.intValue
        if let sender = sns["sender"] as? [String: Any], let id = sender["id"] as? String, !id.isEmpty,
           let name = sender["display_name"] as? String, !name.isEmpty {
            self.sender = Sender(id: id, displayName: name,
                                 avatarURL: (sender["avatar_url"] as? String).flatMap(URL.init(string:)))
        }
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

    /// Where the user meant to go: the tapped button's `url`, else the
    /// notification's (for an open). Nil for a dismissal or a foreground
    /// presentation, and when the message set none.
    public var url: URL? {
        switch kind {
        case .opened:
            return payload?.url
        case .action(let id), .textReply(let id, _):
            return payload?.actions.first { $0.id == id }?.url ?? payload?.url
        case .dismissed, .presentedForeground:
            return nil
        }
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
