#if canImport(UserNotifications)
import Foundation
import UserNotifications

/// SNS's notification categories. A message's buttons (`sns.actions`, at
/// most 3) become a category the extension registers on the fly, named by
/// a hash of the buttons so equal sets share one. Every SNS category has
/// `.customDismissAction`, so dismissals are reported. A message without
/// buttons or an app category gets `sns`, which only adds that.
enum SNSCategories {
    static let prefix = "sns"
    /// The category for messages without buttons.
    static let plain = "sns"
    /// SNS categories kept registered; beyond it the least recently used go
    /// (a notification still showing one loses its buttons, not itself).
    static let cap = 32

    /// The category identifier for a set of buttons.
    static func identifier(for actions: [SNSPayload.Action]) -> String {
        guard !actions.isEmpty else { return plain }
        // FNV-1a over what the category is made of: stable across launches
        // and SDK versions (Swift's Hasher is seeded per process).
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for action in actions {
            for byte in "\(action.id)\u{1f}\(action.title)\u{1f}\(action.type)\u{1f}\(action.url != nil)\u{1e}".utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
        }
        return "\(prefix).a.\(String(hash, radix: 16))"
    }

    static func isSNS(_ identifier: String) -> Bool {
        identifier == plain || identifier.hasPrefix(prefix + ".")
    }

    /// The category for a set of buttons. `default` opens the app, as does
    /// any button with a `url`; `destructive` is red and stays in the
    /// background; `auth_required` needs the device unlocked; `text_input`
    /// asks for a reply.
    static func category(for actions: [SNSPayload.Action], textInputButtonTitle: String) -> UNNotificationCategory {
        let built: [UNNotificationAction] = actions.prefix(SNSPayload.maxActions).map { action in
            var options: UNNotificationActionOptions = []
            switch action.type {
            case "destructive": options.insert(.destructive)
            case "auth_required": options.insert(.authenticationRequired)
            case "text_input": break
            default: options.insert(.foreground)
            }
            if action.url != nil {
                options.insert(.foreground)
            }
            if action.type == "text_input" {
                return UNTextInputNotificationAction(identifier: action.id, title: action.title, options: options,
                                                     textInputButtonTitle: textInputButtonTitle,
                                                     textInputPlaceholder: "")
            }
            return UNNotificationAction(identifier: action.id, title: action.title, options: options)
        }
        return UNNotificationCategory(identifier: identifier(for: actions), actions: built, intentIdentifiers: [],
                                      options: [.customDismissAction])
    }

    /// The registered categories with `category` added: the app's kept as
    /// they are, SNS's capped by least recent use (`recent`, most recent
    /// last). `categories` is nil when `category` is already registered
    /// (nothing to set); `recent` always moves it to the end.
    static func merge(_ category: UNNotificationCategory, into existing: Set<UNNotificationCategory>,
                      recent: [String]) -> (categories: Set<UNNotificationCategory>?, recent: [String]) {
        var order = recent.filter { $0 != category.identifier } + [category.identifier]
        if existing.contains(where: { $0.identifier == category.identifier }) {
            return (nil, order)
        }
        var categories = existing.filter { $0.identifier != category.identifier }
        categories.insert(category)
        let sns = categories.filter { isSNS($0.identifier) }
        if sns.count > cap {
            // Unknown to `recent` (registered by an older process) counts as
            // least recent.
            let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: max)
            let evict = sns.sorted { rank[$0.identifier, default: -1] < rank[$1.identifier, default: -1] }
                .prefix(sns.count - cap).map(\.identifier)
            categories = categories.filter { !evict.contains($0.identifier) }
            order.removeAll { evict.contains($0) }
        }
        return (categories, order)
    }
}

/// Where categories are registered: UNUserNotificationCenter, or a fake.
protocol CategoryRegistry: Sendable {
    func categories() async -> Set<UNNotificationCategory>
    func setCategories(_ categories: Set<UNNotificationCategory>)
}

struct SystemCategoryRegistry: CategoryRegistry {
    func categories() async -> Set<UNNotificationCategory> {
        await UNUserNotificationCenter.current().notificationCategories()
    }

    func setCategories(_ categories: Set<UNNotificationCategory>) {
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }
}

extension SNS {
    /// Registers your app's notification categories without removing SNS's.
    /// `setNotificationCategories` replaces every category, including the
    /// ones SNS's extension registered for messages with buttons, so call
    /// this instead of it.
    public static func setAppCategories(_ categories: Set<UNNotificationCategory>) async {
        await setAppCategories(categories, registry: SystemCategoryRegistry())
    }

    static func setAppCategories(_ categories: Set<UNNotificationCategory>, registry: CategoryRegistry) async {
        let sns = await registry.categories().filter { SNSCategories.isSNS($0.identifier) }
        let ours = Set(sns.map(\.identifier))
        registry.setCategories(sns.union(categories.filter { !ours.contains($0.identifier) }))
    }
}
#endif

/// The app icon badge with `sns.badge_inc`. The counter lives in the App
/// Group's defaults (`SNSCore.Key.badge`), shared by the app (reset to 0 by
/// `SNS.resetBadge`) and the extension.
enum BadgeMath {
    /// What to show and what to store:
    ///
    /// - a badge SNS set (`aps.badge`) is shown as is and becomes the
    ///   counter;
    /// - an increment applies to the counter (0 when never set), at least 0;
    /// - without a readable counter (no App Group), an increment can't be
    ///   computed: the system shows whatever SNS sent, if anything.
    static func apply(set: Int?, increment: Int?, counter: Int?, counterAvailable: Bool)
        -> (show: Int?, store: Int?) {
        if let set {
            return (nil, counterAvailable ? max(0, set) : nil)
        }
        guard let increment, counterAvailable else {
            return (nil, nil)
        }
        let next = max(0, (counter ?? 0) + increment)
        return (next, next)
    }
}
