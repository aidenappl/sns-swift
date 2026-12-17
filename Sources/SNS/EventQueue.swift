import Foundation
#if canImport(SNSProto)
import SNSProto // SwiftPM. CocoaPods compiles the generated code into SNS itself.
#endif

/// One event waiting for TrackEvents: an interaction with a notification or
/// an outcome. Never holds a reply's text.
struct QueuedEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case interaction, outcome }

    /// A lowercase UUIDv7, made when the event happened. SNS dedupes by it,
    /// and the queue keeps one file per id.
    var id: String
    var kind: Kind
    var occurredAt: Date
    /// Interactions: `received`, `presented_foreground`, `opened`, `action`,
    /// `dismissed`, `text_reply`.
    var type: String?
    var deliveryId: String?
    var messageId: String?
    var actionId: String?
    /// Outcomes.
    var name: String?
    var value: Double?

    var interaction: Sns_V1_InteractionEvent {
        var event = Sns_V1_InteractionEvent()
        event.id = id
        event.type = Self.interactionTypes[type ?? ""] ?? .unspecified
        event.occurredAt = .init(date: occurredAt)
        event.deliveryID = deliveryId ?? ""
        event.messageID = messageId ?? ""
        event.actionID = actionId ?? ""
        return event
    }

    var outcome: Sns_V1_OutcomeEvent {
        var event = Sns_V1_OutcomeEvent()
        event.id = id
        event.name = name ?? ""
        if let value {
            event.value = value
        }
        event.occurredAt = .init(date: occurredAt)
        event.messageID = messageId ?? ""
        return event
    }

    static let interactionTypes: [String: Sns_V1_InteractionType] = [
        "received": .received,
        "presented_foreground": .presentedForeground,
        "opened": .opened,
        "action": .action,
        "dismissed": .dismissed,
        "text_reply": .textReply,
    ]
}

/// The durable event queue: one JSON file per event in a directory (the App
/// Group's, so the notification service extension can add to it). A file
/// per event keeps writers in different processes apart without locks:
/// creating a file is atomic, deleting one twice is harmless, and an event
/// queued twice (same id) is one file.
///
/// Reading and removing are for the app's flush (`SNSCore.flushEvents`);
/// any process may `add`.
struct EventQueue: Sendable {
    /// SNS refuses events older than this, so the queue drops them.
    static let maxAge: TimeInterval = 7 * 24 * 3600
    /// The most events kept; beyond it the oldest go. Bounds the disk an
    /// offline device spends.
    static let maxEvents = 1000

    let directory: URL

    /// `<container>/Library/Application Support/SNS/events`, in the App
    /// Group's container when there is one.
    static func defaultDirectory(appGroup: String?) -> URL {
        let fm = FileManager.default
        let base: URL
        if let appGroup, let container = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            base = container.appendingPathComponent("Library/Application Support", isDirectory: true)
        } else {
            base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        }
        return base.appendingPathComponent("SNS/events", isDirectory: true)
    }

    /// Queues an event. Idempotent per id. Fails when the file can't be
    /// written (before the device's first unlock, or a full disk).
    func add(_ event: QueuedEvent) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = file(event.id)
        if fm.fileExists(atPath: url.path) {
            return
        }
        // Written whole to a temporary file, then linked into place: a
        // reader never sees half an event, and link(2) fails rather than
        // overwrite, so of two writers racing on one id the first wins.
        let temp = directory.appendingPathComponent(".\(event.id).\(UUID().uuidString).tmp")
        try JSONEncoder().encode(event).write(to: temp)
        defer { try? fm.removeItem(at: temp) }
        do {
            try fm.linkItem(at: temp, to: url)
        } catch CocoaError.fileWriteFileExists {
            return
        }
    }

    /// The queued events, oldest first (UUIDv7 file names sort by time).
    /// Events older than `maxAge`, beyond `maxEvents`, or unreadable are
    /// deleted on the way; `dropped` counts them.
    func pending(now: Date) -> (events: [QueuedEvent], dropped: Int) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else {
            return ([], 0)
        }
        var events: [QueuedEvent] = []
        var dropped = 0
        // A writer that died between writing and linking left its temporary
        // file: gone after an hour.
        for name in names where name.hasSuffix(".tmp") {
            let url = directory.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            if let modified, now.timeIntervalSince(modified) > 3600 {
                try? fm.removeItem(at: url)
            }
        }
        for name in names.filter({ $0.hasSuffix(".json") }).sorted() {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let event = try? JSONDecoder().decode(QueuedEvent.self, from: data) else {
                // Unreadable: corrupt, or written by a newer SDK. Partially
                // written files can't occur (see add).
                try? fm.removeItem(at: url)
                dropped += 1
                continue
            }
            if now.timeIntervalSince(event.occurredAt) > Self.maxAge {
                try? fm.removeItem(at: url)
                dropped += 1
                continue
            }
            events.append(event)
        }
        if events.count > Self.maxEvents {
            let excess = events.count - Self.maxEvents
            remove(events.prefix(excess).map(\.id))
            events.removeFirst(excess)
            dropped += excess
        }
        return (events, dropped)
    }

    func remove<S: Sequence>(_ ids: S) where S.Element == String {
        for id in ids {
            try? FileManager.default.removeItem(at: file(id))
        }
    }

    private func file(_ id: String) -> URL {
        directory.appendingPathComponent(id + ".json")
    }
}

/// One TrackEvents call's worth: up to `perList` of each list, oldest first.
struct EventBatch: Equatable {
    static let perList = 100

    var interactions: [QueuedEvent] = []
    var outcomes: [QueuedEvent] = []

    var isEmpty: Bool { interactions.isEmpty && outcomes.isEmpty }
    var ids: [String] { interactions.map(\.id) + outcomes.map(\.id) }

    init(_ events: [QueuedEvent]) {
        for event in events {
            switch event.kind {
            case .interaction where interactions.count < Self.perList:
                interactions.append(event)
            case .outcome where outcomes.count < Self.perList:
                outcomes.append(event)
            default:
                continue
            }
        }
    }

    var request: Sns_V1_TrackEventsRequest {
        var req = Sns_V1_TrackEventsRequest()
        req.interactions = interactions.map(\.interaction)
        req.outcomes = outcomes.map(\.outcome)
        return req
    }
}

/// How long to wait after the nth consecutive failed flush: 5 s doubling to
/// 30 minutes, with ±20% jitter so a fleet that lost SNS together doesn't
/// come back together.
enum Backoff {
    static let base: TimeInterval = 5
    static let cap: TimeInterval = 30 * 60

    static func delay(afterFailures failures: Int, jitter: Double = Double.random(in: -0.2...0.2)) -> TimeInterval {
        let exponent = Double(max(0, min(failures - 1, 20)))
        return min(cap, base * pow(2, exponent)) * (1 + jitter)
    }
}
