#if canImport(UserNotifications)
import Foundation
import UserNotifications

/// What the notification service extension works with. The service builds
/// it from the App Group; tests use fakes.
struct ExtensionContext: Sendable {
    var fetcher: MediaFetcher
    var categories: CategoryRegistry
    /// The App Group's defaults (the badge counter, category recency); nil
    /// without an App Group.
    var store: KeyValueStore?
    /// The App Group's event queue, for received receipts; nil without one
    /// (the app couldn't read the extension's own container).
    var queue: EventQueue?
    var clock: SNSClock
    var log: SNSLog
    var textInputButtonTitle: String
    /// Where downloaded media waits to be attached, and where `MediaSweep`
    /// clears what earlier runs left (APL-761).
    var mediaDirectory: URL = FileManager.default.temporaryDirectory
}

/// The service extension's work on one SNS notification, in order of cost:
/// the received receipt, the badge, the buttons' category, then media
/// within the time budget. Each step that fails leaves the content as it
/// was (text is always delivered). `progress` gets the content after each
/// step that changed it, for `serviceExtensionTimeWillExpire`.
struct NotificationProcessor: Sendable {
    static let recentCategoriesKey = "categories"

    let context: ExtensionContext

    func process(_ original: UNNotificationContent, budget: TimeBudget,
                 progress: (UNNotificationContent) -> Void) async -> UNMutableNotificationContent {
        // swiftlint:disable:next force_cast
        let content = original.mutableCopy() as! UNMutableNotificationContent
        // Before this run downloads anything, so none of its files exist yet.
        let swept = MediaSweep(directory: context.mediaDirectory, clock: context.clock).run()
        if swept > 0 {
            context.log.info("removed \(swept) stale media files")
        }
        guard let payload = SNSPayload(userInfo: content.userInfo) else {
            return content // not SNS's: left alone
        }
        recordReceived(payload)
        applyBadge(payload, to: content)
        await applyCategory(payload, to: content)
        progress(content.copy() as! UNNotificationContent) // swiftlint:disable:this force_cast
        if let media = payload.media {
            await attach(media, to: content, budget: budget)
        }
        return content
    }

    // MARK: - Steps

    /// Queues `received` for the app to send: S2's event queue in the App
    /// Group, so the extension makes no network call of its own.
    func recordReceived(_ payload: SNSPayload) {
        guard let queue = context.queue else { return }
        let now = context.clock.now()
        do {
            try queue.add(QueuedEvent(id: UUIDv7.string(at: now), kind: .interaction, occurredAt: now,
                                      type: "received", deliveryId: payload.deliveryId, messageId: payload.messageId))
        } catch {
            context.log.error("the received receipt couldn't be queued (storage unavailable)")
        }
    }

    func applyBadge(_ payload: SNSPayload, to content: UNMutableNotificationContent) {
        let counter = context.store?.data(for: SNSCore.Key.badge).flatMap { try? JSONDecoder().decode(Int.self, from: $0) }
        let (show, store) = BadgeMath.apply(set: content.badge?.intValue, increment: payload.badgeIncrement,
                                            counter: counter, counterAvailable: context.store != nil)
        if let show {
            content.badge = NSNumber(value: show)
        }
        if let store {
            context.store?.set(try? JSONEncoder().encode(store), for: SNSCore.Key.badge)
        }
    }

    /// Buttons become an SNS category; a message without buttons keeps the
    /// app's category if it named one, else gets `sns` (dismissals only).
    func applyCategory(_ payload: SNSPayload, to content: UNMutableNotificationContent) async {
        if payload.actions.isEmpty && !content.categoryIdentifier.isEmpty {
            return
        }
        let category = SNSCategories.category(for: payload.actions, textInputButtonTitle: context.textInputButtonTitle)
        let recent = context.store?.data(for: Self.recentCategoriesKey)
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        let (categories, order) = SNSCategories.merge(category, into: await context.categories.categories(),
                                                      recent: recent)
        if let categories {
            context.categories.setCategories(categories)
            // Reading them back waits for the registration to land, so the
            // notification doesn't show before its buttons exist.
            _ = await context.categories.categories()
        }
        context.store?.set(try? JSONEncoder().encode(order), for: Self.recentCategoriesKey)
        content.categoryIdentifier = category.identifier
    }

    /// Downloads the media within its size limit and the time left, and
    /// attaches it. Any failure leaves the notification as text.
    func attach(_ media: SNSPayload.Media, to content: UNMutableNotificationContent, budget: TimeBudget) async {
        guard let family = MediaFormat.family(of: media.type) else {
            context.log.error("media not attached: unknown type")
            return
        }
        guard let timeout = budget.fetchTimeout(now: context.clock.now()) else {
            context.log.error("media not attached: out of time")
            return
        }
        let limit = MediaFormat(family: family, fileExtension: "", typeIdentifier: "").maxBytes
        let fetched: FetchedFile
        do {
            fetched = try await context.fetcher.fetch(media.url, maxBytes: limit, timeout: timeout)
        } catch {
            context.log.error("media not attached: \(Self.describe(error))")
            return
        }
        defer { try? FileManager.default.removeItem(at: fetched.file) }
        guard let format = MediaFormat.resolve(type: media.type, url: media.url, mimeType: fetched.mimeType) else {
            context.log.error("media not attached: a file type notifications can't show")
            return
        }
        // Attachments are typed by their file name's extension.
        let named = fetched.file.deletingLastPathComponent()
            .appendingPathComponent("sns-media-\(UUID().uuidString).\(format.fileExtension)")
        do {
            try FileManager.default.moveItem(at: fetched.file, to: named)
            let attachment = try UNNotificationAttachment(
                identifier: "sns-media", url: named,
                options: [UNNotificationAttachmentOptionsTypeHintKey: format.typeIdentifier])
            content.attachments = [attachment]
        } catch {
            try? FileManager.default.removeItem(at: named)
            context.log.error("media not attached: the system refused the file")
        }
    }

    /// Copies what a rebuilt content (`updating(from:)` for a communication
    /// notification) must keep from the processed one: the presentation
    /// fields from `aps` (interruption level, relevance score, thread id,
    /// summary argument) and SNS's work (category, badge, attachments).
    static func carryOver(from source: UNNotificationContent, to target: UNMutableNotificationContent) {
        target.threadIdentifier = source.threadIdentifier
        target.interruptionLevel = source.interruptionLevel
        target.relevanceScore = source.relevanceScore
        // summaryArgument is deprecated (iOS 15 ignores it) but still sent;
        // KVC keeps it without a deprecation warning.
        if let summary = source.value(forKey: "summaryArgument") as? String, !summary.isEmpty {
            target.setValue(summary, forKey: "summaryArgument")
        }
        target.categoryIdentifier = source.categoryIdentifier
        target.badge = source.badge
        target.attachments = source.attachments
    }

    /// An error for the log: never the URL (it may carry a signature).
    static func describe(_ error: Error) -> String {
        switch error {
        case FetchError.tooLarge: return "over the size limit"
        case FetchError.insecure: return "not an https URL"
        case FetchError.failed(let why): return "download failed (\(why))"
        default: return "download failed"
        }
    }
}
#endif
