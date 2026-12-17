#if os(iOS)
import Intents
import UserNotifications

/// SNS's notification service extension. Subclass it as your extension's
/// principal class and name your App Group:
///
/// ```swift
/// import SNS
///
/// final class NotificationService: SNSNotificationService {
///     override var appGroup: String? { "group.com.example.app" }
/// }
/// ```
///
/// For each SNS notification (one with an `sns` block; others pass through
/// untouched) it, within `timeBudget`:
///
/// 1. queues the `received` receipt in the App Group for the app to send;
/// 2. applies `sns.badge_inc` to the App Group's badge counter;
/// 3. registers the message's buttons as a category (`.customDismissAction`
///    on every SNS category, so dismissals are reported);
/// 4. attaches `sns.media` (image or GIF up to 10 MB, audio 5 MB, video
///    50 MB), falling back to text;
/// 5. makes it a communication notification (`INSendMessageIntent`) when it
///    has a sender (`sns.sender`, or `sender(for:payload:)`).
///
/// If time runs out, the most complete content so far is delivered.
open class SNSNotificationService: UNNotificationServiceExtension {
    /// The App Group shared with the app (`SNSOptions.appGroup`). Without
    /// it there are no received receipts and no badge increments.
    open var appGroup: String? { nil }
    /// The work's time limit. Apple allows about 30 seconds.
    open var timeBudget: TimeInterval { 25 }
    /// The send button of a `text_input` action.
    open var textInputButtonTitle: String { "Send" }

    /// The sender of a conversation-style notification: the payload's
    /// `sns.sender`. Override it to build one from your own data (the
    /// payload's `sns.data`, in `request.content.userInfo`). Nil keeps a
    /// regular notification. Needs the Communication Notifications
    /// capability on the app target and `INSendMessageIntent` in the app's
    /// `NSUserActivityTypes` (README, "Communication notifications").
    open func sender(for request: UNNotificationRequest, payload: SNSPayload) -> SNSPayload.Sender? {
        payload.sender
    }

    private let pending = Locked<Pending>(Pending())
    private let log = SNSLog.system
    private let fetcher = URLSessionMediaFetcher()

    private struct Pending {
        var handler: ((UNNotificationContent) -> Void)?
        var best: UNNotificationContent?
    }

    override open func didReceive(_ request: UNNotificationRequest,
                                  withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        pending.update { $0 = Pending(handler: contentHandler, best: request.content) }
        let budget = TimeBudget(deadline: Date().addingTimeInterval(timeBudget))
        let processor = NotificationProcessor(context: ExtensionContext(
            fetcher: fetcher,
            categories: SystemCategoryRegistry(),
            store: appGroup.map { DefaultsStore(suiteName: $0) },
            queue: appGroup.map { EventQueue(directory: EventQueue.defaultDirectory(appGroup: $0)) },
            clock: SystemClock(),
            log: log,
            textInputButtonTitle: textInputButtonTitle
        ))
        // Named apart from sender(for:payload:): a local `sender` shadowing it
        // in its own initializer crashes older compilers (Xcode 26).
        let from: SNSPayload.Sender? = SNSPayload(userInfo: request.content.userInfo)
            .flatMap { payload in self.sender(for: request, payload: payload) }
        let work = Unchecked((request, processor))
        Task {
            let (request, processor) = work.value
            let processed = await processor.process(request.content, budget: budget) { (best: UNNotificationContent) in
                self.offer(best)
            }
            var content: UNNotificationContent = processed
            if let from {
                content = await self.communication(processed, from: from, budget: budget)
            }
            self.deliver(content)
        }
    }

    /// Keeps the most complete content so far, for expiry.
    private func offer(_ best: UNNotificationContent) {
        pending.update { (state: inout Pending) -> Void in
            state.best = best
        }
    }

    override open func serviceExtensionTimeWillExpire() {
        deliver(nil)
    }

    /// Hands the content to the system once: the finished one, or at expiry
    /// the most complete so far.
    private func deliver(_ content: UNNotificationContent?) {
        let (handler, best) = pending.update { state in
            defer { state.handler = nil }
            return (state.handler, content ?? state.best)
        }
        if let handler, let best {
            handler(best)
        }
    }

    /// Makes the content a communication notification: the sender's name
    /// and avatar (fetched within the budget, at most 1 MB), donated as an
    /// incoming `INSendMessageIntent`. On any failure the content is kept.
    private func communication(_ content: UNNotificationContent, from sender: SNSPayload.Sender,
                               budget: TimeBudget) async -> UNNotificationContent {
        var image: INImage?
        if let avatar = sender.avatarURL, let timeout = budget.fetchTimeout(now: Date()) {
            if let file = try? await fetcher.fetch(avatar, maxBytes: 1_000_000, timeout: min(timeout, 5)) {
                image = (try? Data(contentsOf: file.file)).map { INImage(imageData: $0) }
                try? FileManager.default.removeItem(at: file.file)
            }
        }
        let person = INPerson(personHandle: INPersonHandle(value: sender.id, type: .unknown), nameComponents: nil,
                              displayName: sender.displayName, image: image, contactIdentifier: nil,
                              customIdentifier: sender.id)
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText,
                                         content: content.body, speakableGroupName: nil,
                                         conversationIdentifier: content.threadIdentifier.isEmpty
                                             ? sender.id : content.threadIdentifier,
                                         serviceName: nil, sender: person, attachments: nil)
        intent.setImage(image, forParameterNamed: \.sender)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        do {
            try await interaction.donate()
            let updated = try content.updating(from: intent)
            // swiftlint:disable:next force_cast
            let mutable = updated.mutableCopy() as! UNMutableNotificationContent
            NotificationProcessor.carryOver(from: content, to: mutable)
            return mutable
        } catch {
            log.error("not shown as a communication notification (check the capability and NSUserActivityTypes)")
            return content
        }
    }
}

/// Carries a value the compiler can't prove Sendable into a Task: here the
/// request, which is only read.
struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
#endif
