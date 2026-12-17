import Foundation
@testable import SNS
import SNSProto
import XCTest

/// Notification interactions, outcomes and the durable queue.
final class EventTests: XCTestCase {
    static let delivery = "0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
    static let message = "0190A1B2-C3D4-7E5F-8A9B-0C1D2E3F4A00"

    static func userInfo(delivery: String = delivery, version: Int = 1) -> [AnyHashable: Any] {
        ["aps": ["alert": "hi"], "sns": ["v": version, "m": message, "d": delivery], "deep_link": "app://x"]
    }

    /// A harness whose queue directory is removed after the test.
    func harness() -> Harness {
        let env = Harness()
        let directory = env.queue.directory
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return env
    }

    func event(_ kind: SNSNotificationEvent.Kind, userInfo: [AnyHashable: Any] = userInfo()) -> SNSNotificationEvent {
        SNSNotificationEvent(kind: kind, notificationId: "n-1", userInfo: userInfo)
    }

    // MARK: - Recording

    func testOpenedIsQueuedThenSentAfterTheDebounce() async throws {
        let env = harness()
        await env.core.start()
        await env.core.record(event(.opened))
        XCTAssertEqual(env.queue.pending(now: env.clock.now()).events.count, 1, "queued on disk first")
        XCTAssertEqual(env.scheduler.delays, [SNSCore.flushDebounce])

        await env.scheduler.runNext()
        let sent = try XCTUnwrap(env.sns.sentInteractions.first)
        XCTAssertEqual(sent.type, .opened)
        XCTAssertEqual(sent.deliveryID, Self.delivery)
        XCTAssertEqual(sent.messageID, Self.message.lowercased())
        XCTAssertTrue(sent.actionID.isEmpty)
        XCTAssertEqual(sent.occurredAt.date, env.clock.now())
        XCTAssertEqual(try XCTUnwrap(UUID(uuidString: sent.id)).uuid.6 >> 4, 7, "event ids are UUIDv7")
        XCTAssertEqual(env.sns.calls("TrackEvents").first?.creds.installToken, "sni_test_1")
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty, "removed once sent")
    }

    func testEveryInteractionKind() async throws {
        let env = harness()
        await env.core.start()
        for kind: SNSNotificationEvent.Kind in [.presentedForeground, .opened, .action("like"), .dismissed,
                                                .textReply(actionId: "reply", text: "see you at 6")] {
            await env.core.record(event(kind))
        }
        await env.core.flushEvents(force: true)
        let sent = env.sns.sentInteractions
        XCTAssertEqual(sent.map(\.type), [.presentedForeground, .opened, .action, .dismissed, .textReply])
        XCTAssertEqual(sent.map(\.actionID), ["", "", "like", "", "reply"])
    }

    func testReplyTextNeverLeavesTheDevice() async throws {
        let env = harness()
        await env.core.start()
        var heard: [SNSNotificationEvent.Kind] = []
        let token = SNS.addNotificationListener { heard.append($0.kind) }
        defer { SNS.removeNotificationListener(token) }
        await MainActor.run { SNS.listeners.notify(event(.textReply(actionId: "reply", text: "secret words"))) }
        XCTAssertEqual(heard, [.textReply(actionId: "reply", text: "secret words")], "the app hears the text")

        await env.core.record(event(.textReply(actionId: "reply", text: "secret words")))
        let files = try FileManager.default.contentsOfDirectory(at: env.queue.directory, includingPropertiesForKeys: nil)
        for file in files {
            XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("secret words"))
        }
        await env.core.flushEvents(force: true)
        let req = try XCTUnwrap(env.sns.calls("TrackEvents").first?.message as? Sns_V1_TrackEventsRequest)
        XCTAssertFalse(try req.serializedData().range(of: Data("secret words".utf8)) != nil)
    }

    func testNonSNSNotificationsAreNotRecorded() async throws {
        let env = harness()
        await env.core.start()
        await env.core.record(event(.opened, userInfo: ["aps": ["alert": "hi"]]))
        await env.core.record(event(.opened, userInfo: Self.userInfo(version: 2)))
        await env.core.record(event(.opened, userInfo: Self.userInfo(delivery: "not-a-uuid")))
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
        XCTAssertNil(event(.opened, userInfo: [:]).payload, "listeners see a nil payload")
    }

    func testOverlongActionIdIsNotRecorded() async {
        let env = harness()
        await env.core.start()
        await env.core.record(event(.action(String(repeating: "a", count: 65))))
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
    }

    func testTrackOutcome() async throws {
        let env = harness()
        await env.core.start()
        try await env.core.trackOutcome(name: "  expense_confirmed ", value: 12.5, messageId: Self.message)
        try await env.core.trackOutcome(name: "signed_up", value: nil, messageId: nil)
        for (name, value, message) in [("", nil, nil), (String(repeating: "x", count: 129), nil, nil),
                                       ("ok", Double.nan, nil), ("ok", Double.infinity, nil),
                                       ("ok", nil, "not-a-message")] as [(String, Double?, String?)] {
            do {
                try await env.core.trackOutcome(name: name, value: value, messageId: message)
                XCTFail("expected misuse for \(name.prefix(5)) \(String(describing: value)) \(String(describing: message))")
            } catch SDKError.misuse {}
        }
        await env.core.flushEvents(force: true)
        let sent = env.sns.sentOutcomes
        XCTAssertEqual(sent.map(\.name), ["expense_confirmed", "signed_up"])
        XCTAssertEqual(sent[0].value, 12.5)
        XCTAssertEqual(sent[0].messageID, Self.message.lowercased())
        XCTAssertFalse(sent[1].hasValue)
        XCTAssertEqual(sent[0].attribution, .unspecified, "attribution is SNS's to set")
    }

    // MARK: - Batching

    func testBatchesHoldAtMost100OfEachList() async throws {
        let env = harness()
        await env.core.start()
        for _ in 0..<150 {
            await env.core.record(event(.opened))
            env.clock.advance(0.01)
        }
        for idx in 0..<120 {
            try await env.core.trackOutcome(name: "o\(idx)", value: nil, messageId: nil)
            env.clock.advance(0.01)
        }
        await env.core.flushEvents(force: true)
        let calls = env.sns.calls("TrackEvents").compactMap { $0.message as? Sns_V1_TrackEventsRequest }
        XCTAssertEqual(calls.map(\.interactions.count), [100, 50])
        XCTAssertEqual(calls.map(\.outcomes.count), [100, 20])
        XCTAssertEqual(env.sns.storedEvents.count, 270)
        XCTAssertEqual(env.sns.sentOutcomes.map(\.name), (0..<120).map { "o\($0)" }, "oldest first")
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
    }

    func testRefusedEventsAreDroppedByPosition() async throws {
        let env = harness()
        await env.core.start()
        let foreign = "0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4aff"
        env.sns.foreignDeliveries = [foreign]
        await env.core.record(event(.opened))
        env.clock.advance(1)
        await env.core.record(event(.opened, userInfo: Self.userInfo(delivery: foreign)))
        await env.core.flushEvents(force: true)

        XCTAssertEqual(env.sns.calls("TrackEvents").count, 1, "a refused event is not retried")
        XCTAssertEqual(env.sns.storedEvents.count, 1)
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
        XCTAssertTrue(env.lines.all.contains("1 events refused by SNS and dropped: delivery_id is not a delivery to this install"))
    }

    func testAWhollyRefusedBatchIsDropped() async throws {
        let env = harness()
        await env.core.start()
        await env.core.record(event(.opened))
        env.sns.failures = [.rejected("malformed")]
        await env.core.flushEvents(force: true)
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
        XCTAssertTrue(env.lines.all.contains { $0.contains("refused by SNS and dropped: malformed") })
    }

    // MARK: - Retries

    func testFailedFlushRetriesWithBackoff() async throws {
        let env = harness()
        await env.core.start()
        env.sns.failures = [.unavailable("offline"), .unavailable("offline")]
        await env.core.record(event(.opened))
        await env.scheduler.runNext() // the debounce: fails
        XCTAssertEqual(env.sns.calls("TrackEvents").count, 1)
        XCTAssertEqual(env.scheduler.delays.count, 1, "one retry armed")
        let first = try XCTUnwrap(env.scheduler.delays.first)
        XCTAssertEqual(first, Backoff.base, accuracy: Backoff.base * 0.2)
        XCTAssertTrue(env.lines.all.contains("events not sent: unavailable: offline"))

        // An unforced flush before the backoff ends waits, and re-arms.
        await env.core.flushEvents(force: false)
        XCTAssertEqual(env.sns.calls("TrackEvents").count, 1, "no call before the backoff ends")

        env.clock.advance(first)
        await env.scheduler.runNext() // fails again
        XCTAssertEqual(env.sns.calls("TrackEvents").count, 2)
        let second = try XCTUnwrap(env.scheduler.delays.last)
        XCTAssertEqual(second, Backoff.base * 2, accuracy: Backoff.base * 2 * 0.2, "the backoff doubles")

        env.clock.advance(second)
        while await env.scheduler.runNext() {}
        XCTAssertEqual(env.sns.calls("TrackEvents").count, 3)
        XCTAssertEqual(env.sns.storedEvents.count, 1)
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
    }

    func testARetryAfterALostResponseIsDeduped() async throws {
        let env = harness()
        await env.core.start()
        await env.core.record(event(.opened))
        try await env.core.trackOutcome(name: "bought", value: 3, messageId: nil)
        env.sns.loseResponse = true
        await env.core.flushEvents(force: true)
        XCTAssertEqual(env.queue.pending(now: env.clock.now()).events.count, 2, "kept: the answer never came")

        await env.core.flushEvents(force: true) // foreground: ignores the backoff
        let calls = env.sns.calls("TrackEvents").compactMap { $0.message as? Sns_V1_TrackEventsRequest }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].interactions.map(\.id), calls[1].interactions.map(\.id), "the same ids again")
        XCTAssertEqual(calls[0].outcomes.map(\.id), calls[1].outcomes.map(\.id))
        XCTAssertEqual(env.sns.storedEvents.count, 2, "recorded once")
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
    }

    func testIdsInOneMillisecondKeepTheirOrder() {
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let ids = (0..<5000).map { _ in UUIDv7.string(at: date) }
        XCTAssertEqual(ids, ids.sorted())
        XCTAssertEqual(Set(ids).count, ids.count)
        for id in ids.prefix(50) {
            let uuid = UUID(uuidString: id)!.uuid
            XCTAssertEqual(uuid.6 >> 4, 7)
            XCTAssertEqual(uuid.8 >> 6, 0b10)
        }
    }

    func testBackoffGrowsAndCaps() {
        XCTAssertEqual(Backoff.delay(afterFailures: 1, jitter: 0), 5)
        XCTAssertEqual(Backoff.delay(afterFailures: 2, jitter: 0), 10)
        XCTAssertEqual(Backoff.delay(afterFailures: 4, jitter: 0), 40)
        XCTAssertEqual(Backoff.delay(afterFailures: 50, jitter: 0), Backoff.cap)
        XCTAssertEqual(Backoff.delay(afterFailures: 50, jitter: 0.2), Backoff.cap * 1.2)
    }

    func testEventsWaitForTheInstall() async throws {
        let env = harness()
        await env.core.record(event(.opened)) // before the first report
        await env.core.flushEvents(force: true)
        XCTAssertTrue(env.sns.calls("TrackEvents").isEmpty)

        await env.core.start() // creates the install, then flushes
        XCTAssertEqual(env.sns.storedEvents.count, 1)
    }

    func testUnknownAppKeepsEventsAndSendsNothing() async throws {
        let env = Harness(appId: "sns_test_wrong")
        addTeardownBlock { [directory = env.queue.directory] in try? FileManager.default.removeItem(at: directory) }
        await env.core.start()
        await env.core.record(event(.opened))
        await env.core.flushEvents(force: true)
        XCTAssertTrue(env.sns.calls("TrackEvents").isEmpty)
        XCTAssertEqual(env.queue.pending(now: env.clock.now()).events.count, 1)
    }

    // MARK: - The queue

    func testQueueDedupesByIdAndSortsOldestFirst() throws {
        let env = harness()
        let now = env.clock.now()
        let later = QueuedEvent(id: UUIDv7.string(at: now.addingTimeInterval(1)), kind: .outcome, occurredAt: now,
                                name: "b")
        let earlier = QueuedEvent(id: UUIDv7.string(at: now), kind: .outcome, occurredAt: now, name: "a")
        try env.queue.add(later)
        try env.queue.add(earlier)
        try env.queue.add(later)
        XCTAssertEqual(env.queue.pending(now: now).events.map(\.name), ["a", "b"])
    }

    func testQueueDropsOldAndUnreadableEvents() throws {
        let env = harness()
        let now = env.clock.now()
        let old = now.addingTimeInterval(-EventQueue.maxAge - 60)
        try env.queue.add(QueuedEvent(id: UUIDv7.string(at: old), kind: .outcome, occurredAt: old, name: "old"))
        try env.queue.add(QueuedEvent(id: UUIDv7.string(at: now), kind: .outcome, occurredAt: now, name: "new"))
        try Data("{not json".utf8).write(to: env.queue.directory.appendingPathComponent("zzz.json"))

        let (events, dropped) = env.queue.pending(now: now)
        XCTAssertEqual(events.map(\.name), ["new"])
        XCTAssertEqual(dropped, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.queue.directory.path).count, 1)
    }

    func testQueueKeepsTheNewestWhenOverTheCap() throws {
        let env = harness()
        let now = env.clock.now()
        for idx in 0..<(EventQueue.maxEvents + 5) {
            let at = now.addingTimeInterval(Double(idx) / 1000)
            try env.queue.add(QueuedEvent(id: UUIDv7.string(at: at), kind: .outcome, occurredAt: at, name: "o\(idx)"))
        }
        let (events, dropped) = env.queue.pending(now: now.addingTimeInterval(10))
        XCTAssertEqual(events.count, EventQueue.maxEvents)
        XCTAssertEqual(dropped, 5)
        XCTAssertEqual(events.first?.name, "o5")
    }

    func testOldEventsAreDroppedNotSent() async throws {
        let env = harness()
        await env.core.start()
        await env.core.record(event(.opened))
        env.clock.advance(EventQueue.maxAge + 60)
        await env.core.flushEvents(force: true)
        XCTAssertTrue(env.sns.calls("TrackEvents").isEmpty)
        XCTAssertTrue(env.queue.pending(now: env.clock.now()).events.isEmpty)
    }

    #if canImport(UserNotifications)
    func testResponseKinds() {
        typealias Kind = SNSNotificationEvent.Kind
        XCTAssertEqual(Kind(actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier", userText: nil), .opened)
        XCTAssertEqual(Kind(actionIdentifier: "com.apple.UNNotificationDismissActionIdentifier", userText: nil), .dismissed)
        XCTAssertEqual(Kind(actionIdentifier: "like", userText: nil), .action("like"))
        XCTAssertEqual(Kind(actionIdentifier: "reply", userText: "ok"), .textReply(actionId: "reply", text: "ok"))
    }
    #endif
}
