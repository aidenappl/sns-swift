import Foundation
@testable import SNS
import UserNotifications
import XCTest

/// The notification service extension's logic, on macOS: payload parsing,
/// media formats and limits, categories, badge math, and the processor.
final class ExtensionTests: XCTestCase {
    static let delivery = "0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
    static let message = "0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a00"

    static func sns(_ extra: [String: Any] = [:]) -> [AnyHashable: Any] {
        var sns: [String: Any] = ["v": 1, "m": message, "d": delivery]
        sns.merge(extra) { _, new in new }
        return ["aps": ["alert": ["title": "Hi", "body": "There"]], "sns": sns]
    }

    // MARK: - Payload

    func testFullPayload() throws {
        let payload = try XCTUnwrap(SNSPayload(userInfo: Self.sns([
            "url": "app://orders/7",
            "media": ["type": "image", "url": "https://cdn.example.com/a.png"],
            "actions": [["id": "like", "title": "Like", "type": "default", "url": "app://like"],
                        ["id": "reply", "title": "Reply", "type": "text_input"]],
            "badge_inc": 2,
            "sender": ["id": "u-1", "display_name": "Ada", "avatar_url": "https://cdn.example.com/ada.png"],
            "data": ["k": "v"],
        ])))
        XCTAssertEqual(payload.deliveryId, Self.delivery)
        XCTAssertEqual(payload.messageId, Self.message)
        XCTAssertEqual(payload.url?.absoluteString, "app://orders/7")
        XCTAssertEqual(payload.media, SNSPayload.Media(type: "image", url: URL(string: "https://cdn.example.com/a.png")!))
        XCTAssertEqual(payload.actions.map(\.id), ["like", "reply"])
        XCTAssertEqual(payload.actions[0].url?.absoluteString, "app://like")
        XCTAssertEqual(payload.actions[1].type, "text_input")
        XCTAssertEqual(payload.badgeIncrement, 2)
        XCTAssertEqual(payload.sender, SNSPayload.Sender(id: "u-1", displayName: "Ada",
                                                         avatarURL: URL(string: "https://cdn.example.com/ada.png")))
    }

    func testMalformedPartsAreLeftOut() throws {
        let payload = try XCTUnwrap(SNSPayload(userInfo: Self.sns([
            "media": ["type": "image"],
            "actions": [["id": "", "title": "No id"], ["id": "a"], ["id": "1", "title": "One"], ["id": "2", "title": "Two"],
                        ["id": "3", "title": "Three"], ["id": "4", "title": "Four"]],
            "badge_inc": "two",
            "sender": ["id": "u-1"],
        ])))
        XCTAssertNil(payload.media)
        XCTAssertEqual(payload.actions.map(\.id), ["1"], "only the first 3 entries are read; invalid ones skipped")
        XCTAssertEqual(payload.actions[0].type, "default")
        XCTAssertNil(payload.badgeIncrement)
        XCTAssertNil(payload.sender, "a sender needs a display name")
    }

    func testEventURL() {
        let info = Self.sns(["url": "app://home", "actions": [["id": "go", "title": "Go", "url": "app://go"],
                                                             ["id": "stay", "title": "Stay"]]])
        func url(_ kind: SNSNotificationEvent.Kind) -> String? {
            SNSNotificationEvent(kind: kind, notificationId: "n", userInfo: info).url?.absoluteString
        }
        XCTAssertEqual(url(.opened), "app://home")
        XCTAssertEqual(url(.action("go")), "app://go")
        XCTAssertEqual(url(.action("stay")), "app://home", "a button without a url opens the notification's")
        XCTAssertNil(url(.dismissed))
    }

    // MARK: - Media

    func testMediaFormats() {
        let png = URL(string: "https://x.example/a.png")!
        let bare = URL(string: "https://x.example/media")!
        XCTAssertEqual(MediaFormat.resolve(type: "image", url: bare, mimeType: "image/png; charset=binary")?.fileExtension, "png")
        XCTAssertEqual(MediaFormat.resolve(type: "image", url: png, mimeType: "image/jpeg")?.fileExtension, "jpg",
                       "the response's MIME type wins over the URL")
        XCTAssertEqual(MediaFormat.resolve(type: "image", url: png, mimeType: "application/octet-stream")?.fileExtension,
                       "png", "an unhelpful MIME type falls back to the extension")
        XCTAssertEqual(MediaFormat.resolve(type: "gif", url: bare, mimeType: nil)?.typeIdentifier, "com.compuserve.gif")
        XCTAssertEqual(MediaFormat.resolve(type: "image", url: bare, mimeType: nil)?.fileExtension, "jpg")
        XCTAssertEqual(MediaFormat.resolve(type: "audio", url: URL(string: "https://x.example/a.MP3?sig=1")!,
                                           mimeType: nil)?.typeIdentifier, "public.mp3")
        XCTAssertEqual(MediaFormat.resolve(type: "video", url: bare, mimeType: "video/quicktime")?.fileExtension, "mov")
        XCTAssertNil(MediaFormat.resolve(type: "image", url: bare, mimeType: "image/webp"), "notifications can't show webp")
        XCTAssertNil(MediaFormat.resolve(type: "image", url: bare, mimeType: "video/mp4"), "another family's file")
        XCTAssertNil(MediaFormat.resolve(type: "image", url: URL(string: "https://x.example/a.mp4")!, mimeType: nil))
        XCTAssertNil(MediaFormat.resolve(type: "document", url: png, mimeType: nil))
    }

    func testMediaLimitsAreApples() {
        func limit(_ type: String) -> Int64? {
            MediaFormat.resolve(type: type, url: URL(string: "https://x.example/m")!, mimeType: nil)?.maxBytes
        }
        XCTAssertEqual(limit("image"), 10_000_000)
        XCTAssertEqual(limit("gif"), 10_000_000)
        XCTAssertEqual(limit("audio"), 5_000_000)
        XCTAssertEqual(limit("video"), 50_000_000)
    }

    func testTimeBudget() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let budget = TimeBudget(deadline: start.addingTimeInterval(25))
        XCTAssertEqual(budget.fetchTimeout(now: start), 24)
        XCTAssertEqual(budget.fetchTimeout(now: start.addingTimeInterval(23)), 1)
        XCTAssertNil(budget.fetchTimeout(now: start.addingTimeInterval(24.5)))
    }

    func testFetcherRefusesPlainHTTP() async {
        do {
            _ = try await URLSessionMediaFetcher().fetch(URL(string: "http://x.example/a.png")!, maxBytes: 10, timeout: 1)
            XCTFail("expected insecure")
        } catch FetchError.insecure {} catch { XCTFail("\(error)") }
    }

    // MARK: - Categories

    static func action(_ id: String, _ type: String = "default", url: String? = nil) -> SNSPayload.Action {
        SNSPayload.Action(id: id, title: id.capitalized, type: type, url: url.flatMap(URL.init(string:)))
    }

    func testCategoryIdentifiers() {
        let one = [Self.action("like"), Self.action("hide", "destructive")]
        XCTAssertEqual(SNSCategories.identifier(for: one), SNSCategories.identifier(for: one))
        XCTAssertTrue(SNSCategories.identifier(for: one).hasPrefix("sns.a."))
        XCTAssertNotEqual(SNSCategories.identifier(for: one), SNSCategories.identifier(for: [Self.action("like")]))
        XCTAssertNotEqual(SNSCategories.identifier(for: [Self.action("like")]),
                          SNSCategories.identifier(for: [Self.action("like", url: "app://x")]))
        XCTAssertEqual(SNSCategories.identifier(for: []), "sns")
        XCTAssertEqual(SNSCategories.identifier(for: one), "sns.a.6ff57a63a4a67c5c", "stable across releases (FNV-1a, checked independently)")
    }

    func testCategoryActions() throws {
        let category = SNSCategories.category(for: [
            Self.action("open"), Self.action("delete", "destructive"), Self.action("reply", "text_input"),
            Self.action("extra"),
        ], textInputButtonTitle: "Send")
        XCTAssertTrue(category.options.contains(.customDismissAction))
        XCTAssertEqual(category.actions.map(\.identifier), ["open", "delete", "reply"], "at most 3 buttons")
        XCTAssertEqual(category.actions[0].options, [.foreground])
        XCTAssertEqual(category.actions[1].options, [.destructive])
        let reply = try XCTUnwrap(category.actions[2] as? UNTextInputNotificationAction)
        XCTAssertEqual(reply.textInputButtonTitle, "Send")

        let other = SNSCategories.category(for: [Self.action("unlock", "auth_required"),
                                                 Self.action("view", "destructive", url: "app://v")],
                                           textInputButtonTitle: "Send")
        XCTAssertEqual(other.actions[0].options, [.authenticationRequired])
        XCTAssertEqual(other.actions[1].options, [.destructive, .foreground], "a url opens the app")
        XCTAssertTrue(SNSCategories.category(for: [], textInputButtonTitle: "Send").options.contains(.customDismissAction))
    }

    func testCategoryMergeKeepsAppCategoriesAndCapsSNSOnes() throws {
        let app = UNNotificationCategory(identifier: "chat", actions: [], intentIdentifiers: [])
        let new = SNSCategories.category(for: [Self.action("a")], textInputButtonTitle: "Send")
        let added = SNSCategories.merge(new, into: [app], recent: [])
        XCTAssertEqual(Set(try XCTUnwrap(added.categories).map(\.identifier)), ["chat", new.identifier])
        XCTAssertEqual(added.recent, [new.identifier])

        let again = SNSCategories.merge(new, into: try XCTUnwrap(added.categories), recent: ["x", new.identifier, "y"])
        XCTAssertNil(again.categories, "already registered: nothing to set")
        XCTAssertEqual(again.recent, ["x", "y", new.identifier], "but it is the most recent")

        var existing: Set<UNNotificationCategory> = [app]
        var recent: [String] = []
        for idx in 0..<SNSCategories.cap {
            let category = SNSCategories.category(for: [Self.action("b\(idx)")], textInputButtonTitle: "Send")
            let merged = SNSCategories.merge(category, into: existing, recent: recent)
            existing = try XCTUnwrap(merged.categories)
            recent = merged.recent
        }
        let oldest = recent[0]
        let stranger = UNNotificationCategory(identifier: "sns.a.unknown", actions: [], intentIdentifiers: [],
                                              options: [.customDismissAction])
        existing.insert(stranger) // registered before recency was kept
        let merged = SNSCategories.merge(new, into: existing, recent: recent)
        let ids = Set(try XCTUnwrap(merged.categories).map(\.identifier))
        XCTAssertEqual(ids.filter(SNSCategories.isSNS).count, SNSCategories.cap)
        XCTAssertTrue(ids.contains("chat"), "the app's categories are never evicted")
        XCTAssertTrue(ids.contains(new.identifier))
        XCTAssertFalse(ids.contains("sns.a.unknown"), "unknown recency goes first")
        XCTAssertFalse(ids.contains(oldest), "then the least recently used")
        XCTAssertEqual(merged.recent.count, SNSCategories.cap)
    }

    func testSetAppCategoriesKeepsSNSCategories() async {
        let registry = FakeCategories()
        let sns = SNSCategories.category(for: [Self.action("a")], textInputButtonTitle: "Send")
        registry.setCategories([sns, UNNotificationCategory(identifier: "old", actions: [], intentIdentifiers: [])])
        await SNS.setAppCategories([UNNotificationCategory(identifier: "chat", actions: [], intentIdentifiers: [])],
                                   registry: registry)
        XCTAssertEqual(Set(registry.current.map(\.identifier)), [sns.identifier, "chat"])
    }

    // MARK: - Badge

    func testBadgeMath() {
        XCTAssertTrue(BadgeMath.apply(set: nil, increment: 1, counter: nil, counterAvailable: true) == (1, 1))
        XCTAssertTrue(BadgeMath.apply(set: nil, increment: 2, counter: 3, counterAvailable: true) == (5, 5))
        XCTAssertTrue(BadgeMath.apply(set: nil, increment: -9, counter: 3, counterAvailable: true) == (0, 0))
        XCTAssertTrue(BadgeMath.apply(set: 4, increment: nil, counter: 9, counterAvailable: true) == (nil, 4),
                      "SNS's badge shows as sent and resyncs the counter")
        XCTAssertTrue(BadgeMath.apply(set: nil, increment: 1, counter: nil, counterAvailable: false) == (nil, nil),
                      "no App Group: the server's badge, if any, stands")
        XCTAssertTrue(BadgeMath.apply(set: nil, increment: nil, counter: 3, counterAvailable: true) == (nil, nil))
    }

    // MARK: - The processor

    struct Env {
        let fetcher = FakeFetcher()
        let categories = FakeCategories()
        let store = MemoryStore()
        let clock = FakeClock()
        let lines = LogLines()
        let queue: EventQueue
        /// The run's temporary directory: downloads, attachments, the sweep.
        let media: URL
        let processor: NotificationProcessor

        init(appGroup: Bool = true) {
            queue = EventQueue(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("sns-swift-tests-" + UUID().uuidString, isDirectory: true))
            media = FileManager.default.temporaryDirectory
                .appendingPathComponent("sns-swift-tests-media-" + UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
            fetcher.directory = media
            let lines = self.lines
            processor = NotificationProcessor(context: ExtensionContext(
                fetcher: fetcher, categories: categories, store: appGroup ? store : nil, queue: appGroup ? queue : nil,
                clock: clock, log: SNSLog { _, line in lines.append(line) }, textInputButtonTitle: "Send",
                mediaDirectory: media))
        }

        var budget: TimeBudget { TimeBudget(deadline: clock.now().addingTimeInterval(25)) }

        func content(_ userInfo: [AnyHashable: Any], badge: Int? = nil, category: String = "") -> UNNotificationContent {
            let content = UNMutableNotificationContent()
            content.title = "Hi"
            content.body = "There"
            content.userInfo = userInfo
            content.badge = badge.map { NSNumber(value: $0) }
            content.categoryIdentifier = category
            return content
        }

        func run(_ content: UNNotificationContent) async -> (UNMutableNotificationContent, Int) {
            var progress = 0
            let out = await processor.process(content, budget: budget) { _ in progress += 1 }
            return (out, progress)
        }
    }

    func env(appGroup: Bool = true) -> Env {
        let env = Env(appGroup: appGroup)
        addTeardownBlock { [directory = env.queue.directory, media = env.media] in
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: media)
        }
        return env
    }

    func testNonSNSNotificationsPassThrough() async {
        let env = env()
        let (out, progress) = await env.run(env.content(["aps": ["alert": "x"]], badge: 3))
        XCTAssertEqual(out.badge, 3)
        XCTAssertEqual(out.categoryIdentifier, "")
        XCTAssertEqual(progress, 0)
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
        XCTAssertTrue(env.categories.current.isEmpty)
    }

    func testReceivedReceiptGoesThroughTheQueue() async throws {
        let env = env()
        _ = await env.run(env.content(Self.sns()))
        let event = try XCTUnwrap(env.queue.pending(now: env.clock.now()).events.first)
        XCTAssertEqual(event.type, "received")
        XCTAssertEqual(event.kind, .interaction)
        XCTAssertEqual(event.deliveryId, Self.delivery)
        XCTAssertEqual(event.messageId, Self.message)
        XCTAssertEqual(event.interaction.type, .received)
    }

    func testBadgeIncrementsTheAppGroupCounter() async throws {
        let env = env()
        let (first, _) = await env.run(env.content(Self.sns(["badge_inc": 1])))
        XCTAssertEqual(first.badge, 1)
        let (second, _) = await env.run(env.content(Self.sns(["badge_inc": 2])))
        XCTAssertEqual(second.badge, 3)
        let (set, _) = await env.run(env.content(Self.sns(), badge: 7))
        XCTAssertEqual(set.badge, 7)
        let (after, _) = await env.run(env.content(Self.sns(["badge_inc": 1])))
        XCTAssertEqual(after.badge, 8, "counting on from SNS's badge")
        // SNS.resetBadge stores 0 under the same key.
        env.store.set(try JSONEncoder().encode(0), for: SNSCore.Key.badge)
        let (reset, _) = await env.run(env.content(Self.sns(["badge_inc": 1])))
        XCTAssertEqual(reset.badge, 1)
    }

    func testWithoutAnAppGroupNoReceiptAndNoIncrement() async {
        let env = env(appGroup: false)
        let (out, _) = await env.run(env.content(Self.sns(["badge_inc": 1])))
        XCTAssertNil(out.badge)
        XCTAssertEqual(out.categoryIdentifier, "sns", "categories still work")
    }

    func testButtonsBecomeARegisteredCategory() async throws {
        let env = env()
        let (out, progress) = await env.run(env.content(Self.sns(["actions": [["id": "like", "title": "Like"]]])))
        XCTAssertTrue(out.categoryIdentifier.hasPrefix("sns.a."))
        let registered = try XCTUnwrap(env.categories.current.first { $0.identifier == out.categoryIdentifier })
        XCTAssertEqual(registered.actions.map(\.identifier), ["like"])
        XCTAssertEqual(progress, 1)

        _ = await env.run(env.content(Self.sns(["actions": [["id": "like", "title": "Like"]]])))
        XCTAssertEqual(env.categories.sets, 1, "an existing category isn't registered again")
    }

    func testCategoriesWithoutButtons() async {
        let env = env()
        let (plain, _) = await env.run(env.content(Self.sns()))
        XCTAssertEqual(plain.categoryIdentifier, "sns", "dismissals are reported for every SNS notification")
        let (app, _) = await env.run(env.content(Self.sns(), category: "chat"))
        XCTAssertEqual(app.categoryIdentifier, "chat", "the app's own category is kept")
    }

    func testMediaIsAttached() async throws {
        let env = env()
        env.fetcher.result = .success((Self.png, "image/png"))
        let (out, _) = await env.run(env.content(Self.sns(["media": ["type": "image",
                                                                     "url": "https://cdn.example.com/a"]])))
        let call = try XCTUnwrap(env.fetcher.calls.first)
        XCTAssertEqual(call.maxBytes, 10_000_000)
        XCTAssertEqual(call.timeout, 24)
        XCTAssertEqual(out.attachments.count, 1)
        XCTAssertEqual(out.attachments.first?.type, "public.png")
    }

    // MARK: - Stale media (APL-761)

    /// A file in `directory`, last modified `age` seconds before `now`.
    @discardableResult
    static func file(_ name: String, in directory: URL, age: TimeInterval, now: Date) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    func testMediaSweepRemovesOnlyStaleMediaFiles() throws {
        let env = env()
        let now = env.clock.now()
        let stale = try Self.file("sns-media-old.png", in: env.media, age: 11 * 60, now: now)
        let staleRaw = try Self.file("sns-media-1234", in: env.media, age: 3600, now: now) // a download never renamed
        let fresh = try Self.file("sns-media-new.png", in: env.media, age: 5 * 60, now: now)
        let edge = try Self.file("sns-media-edge.jpg", in: env.media, age: MediaSweep.maxAge, now: now)
        let other = try Self.file("someone-else.png", in: env.media, age: 86_400, now: now)
        let folder = env.media.appendingPathComponent("sns-media-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-86_400)],
                                              ofItemAtPath: folder.path)

        let removed = MediaSweep(directory: env.media, clock: env.clock).run()
        XCTAssertEqual(removed, 2)
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        XCTAssertFalse(exists(stale))
        XCTAssertFalse(exists(staleRaw))
        XCTAssertTrue(exists(fresh), "younger than 10 minutes: maybe still on its way into a notification")
        XCTAssertTrue(exists(edge), "exactly 10 minutes old is kept")
        XCTAssertTrue(exists(other), "only SNS's files")
        XCTAssertTrue(exists(folder), "only files")

        env.clock.advance(6 * 60)
        XCTAssertEqual(MediaSweep(directory: env.media, clock: env.clock).run(), 2, "the rest once they age")
        XCTAssertFalse(exists(fresh))
        XCTAssertTrue(exists(other))
    }

    func testMediaSweepWithoutTheDirectoryIsANoOp() {
        let env = env()
        let missing = env.media.appendingPathComponent("missing", isDirectory: true)
        XCTAssertEqual(MediaSweep(directory: missing, clock: env.clock).run(), 0)
    }

    func testEachRunSweepsBeforeAttachingItsOwnMedia() async throws {
        let env = env()
        let now = env.clock.now()
        let stale = try Self.file("sns-media-old.gif", in: env.media, age: 30 * 60, now: now)
        let fresh = try Self.file("sns-media-recent.gif", in: env.media, age: 60, now: now)
        env.fetcher.result = .success((Self.png, "image/png"))

        let (out, _) = await env.run(env.content(Self.sns(["media": ["type": "image",
                                                                     "url": "https://cdn.example.com/a"]])))
        XCTAssertEqual(out.attachments.count, 1, "media still attaches")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        let mine = try FileManager.default.contentsOfDirectory(atPath: env.media.path)
            .filter { $0.hasPrefix("sns-media-") && $0.hasSuffix(".png") }
        XCTAssertEqual(mine.count, 1, "this run's file is left for the system to take")
        XCTAssertTrue(env.lines.all.contains("removed 1 stale media files"))
    }

    func testMediaFailuresFallBackToText() async throws {
        let env = env()
        let video = Self.sns(["media": ["type": "video", "url": "https://cdn.example.com/v.mp4"]])
        env.fetcher.result = .failure(FetchError.tooLarge)
        let (big, _) = await env.run(env.content(video))
        XCTAssertTrue(big.attachments.isEmpty)
        XCTAssertEqual(big.body, "There")
        XCTAssertEqual(env.fetcher.calls.last?.maxBytes, 50_000_000)
        XCTAssertTrue(env.lines.all.contains("media not attached: over the size limit"))

        env.fetcher.result = .success((Data("<html>".utf8), "text/html"))
        let (wrong, _) = await env.run(env.content(video))
        XCTAssertTrue(wrong.attachments.isEmpty)
        XCTAssertTrue(env.lines.all.contains("media not attached: a file type notifications can't show"))
        XCTAssertFalse(env.lines.all.contains { $0.contains("cdn.example.com") }, "URLs are never logged")
    }

    func testNoDownloadWithoutTime() async {
        let env = env()
        let content = env.content(Self.sns(["media": ["type": "image", "url": "https://cdn.example.com/a.png"]]))
        let out = await env.processor.process(content, budget: TimeBudget(deadline: env.clock.now())) { _ in }
        XCTAssertTrue(env.fetcher.calls.isEmpty)
        XCTAssertTrue(out.attachments.isEmpty)
    }

    func testCarryOver() {
        let source = UNMutableNotificationContent()
        source.threadIdentifier = "t-1"
        source.interruptionLevel = .timeSensitive
        source.relevanceScore = 0.7
        source.setValue("Ada", forKey: "summaryArgument")
        source.categoryIdentifier = "sns.a.1"
        source.badge = 4
        let target = UNMutableNotificationContent()
        NotificationProcessor.carryOver(from: source, to: target)
        XCTAssertEqual(target.threadIdentifier, "t-1")
        XCTAssertEqual(target.interruptionLevel, .timeSensitive)
        XCTAssertEqual(target.relevanceScore, 0.7)
        XCTAssertEqual(target.value(forKey: "summaryArgument") as? String, "Ada")
        XCTAssertEqual(target.categoryIdentifier, "sns.a.1")
        XCTAssertEqual(target.badge, 4)
    }

    /// A 1x1 PNG, built from its bytes.
    static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
}

final class FakeFetcher: MediaFetcher, @unchecked Sendable {
    struct Call { var url: URL; var maxBytes: Int64; var timeout: TimeInterval }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var result: Result<(Data, String?), Error> = .failure(FetchError.failed("unset"))
    /// Where downloads land, like URLSessionMediaFetcher's temporary directory.
    var directory = FileManager.default.temporaryDirectory

    var calls: [Call] { lock.withLock { recorded } }

    func fetch(_ url: URL, maxBytes: Int64, timeout: TimeInterval) async throws -> FetchedFile {
        let result = lock.withLock {
            recorded.append(Call(url: url, maxBytes: maxBytes, timeout: timeout))
            return self.result
        }
        let (data, mime) = try result.get()
        let file = lock.withLock { directory }.appendingPathComponent("sns-media-" + UUID().uuidString)
        try data.write(to: file)
        return FetchedFile(file: file, mimeType: mime)
    }
}

final class FakeCategories: CategoryRegistry, @unchecked Sendable {
    private let lock = NSLock()
    private var registered: Set<UNNotificationCategory> = []
    private var setCount = 0

    var current: Set<UNNotificationCategory> { lock.withLock { registered } }
    var sets: Int { lock.withLock { setCount } }

    func categories() async -> Set<UNNotificationCategory> { current }

    func setCategories(_ categories: Set<UNNotificationCategory>) {
        lock.withLock {
            registered = categories
            setCount += 1
        }
    }
}
