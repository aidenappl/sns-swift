import Foundation
#if canImport(SNSProto)
import SNSProto // SwiftPM. CocoaPods compiles the generated code into SNS itself.
#endif

/// Runs work later: the debounced flush after an event, and retries after
/// a failed one. Tests run the work by hand.
protocol FlushScheduler: Sendable {
    func schedule(after seconds: TimeInterval, _ work: @escaping @Sendable () async -> Void)
}

struct TaskScheduler: FlushScheduler {
    func schedule(after seconds: TimeInterval, _ work: @escaping @Sendable () async -> Void) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            await work()
        }
    }
}

/// Interaction events and outcomes: queued on disk (`EventQueue`), sent in
/// TrackEvents batches, retried with backoff.
extension SNSCore {
    /// Events queued within this many seconds go in one batch.
    static let flushDebounce: TimeInterval = 2
    /// Batches sent per flush, so one flush can't run unbounded.
    static let batchesPerFlush = 10

    // MARK: - Recording

    /// Records what the user did with a notification. Only SNS
    /// notifications (with an `sns` block) are recorded; a reply's text
    /// never is.
    func record(_ event: SNSNotificationEvent) {
        guard let payload = event.payload, let (type, actionId) = event.queued else {
            return
        }
        if let actionId, actionId.count > 64 {
            deps.log.error("notification action identifiers longer than 64 characters aren't recorded")
            return
        }
        let now = deps.clock.now()
        enqueue(QueuedEvent(id: UUIDv7.string(at: now), kind: .interaction, occurredAt: now, type: type,
                            deliveryId: payload.deliveryId, messageId: payload.messageId,
                            actionId: actionId?.isEmpty == true ? nil : actionId))
    }

    /// Records an outcome: a conversion the app cares about. `name` is 1–128
    /// characters; `value` must be finite; `messageId` attributes it to a
    /// message delivered to this install directly.
    func trackOutcome(name: String, value: Double?, messageId: String?) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 128 else {
            throw SDKError.misuse("an outcome name is 1-128 characters")
        }
        if let value, !value.isFinite {
            throw SDKError.misuse("an outcome value must be a finite number")
        }
        var message: String?
        if let messageId {
            guard let uuid = UUID(uuidString: messageId) else {
                throw SDKError.misuse("messageId must be an SNS message id")
            }
            message = uuid.uuidString.lowercased()
        }
        let now = deps.clock.now()
        enqueue(QueuedEvent(id: UUIDv7.string(at: now), kind: .outcome, occurredAt: now, messageId: message,
                            name: name, value: value))
    }

    private func enqueue(_ event: QueuedEvent) {
        do {
            try deps.queue.add(event)
        } catch {
            deps.log.error("an event couldn't be queued (storage unavailable)")
            return
        }
        scheduleFlush(after: Self.flushDebounce)
    }

    // MARK: - Sending

    /// Sends the queued events, unless a failed flush's backoff is still
    /// running (`force` ignores it: foreground, background, a new install).
    func flushEvents(force: Bool) async {
        _ = try? await serial { [self] in await self.flushNow(force: force) }
    }

    func scheduleFlush(after seconds: TimeInterval) {
        guard !flushScheduled else { return }
        flushScheduled = true
        deps.scheduler.schedule(after: seconds) { [self] in
            await self.scheduledFlushDue()
        }
    }

    private func scheduledFlushDue() async {
        flushScheduled = false
        await flushEvents(force: false)
    }

    func flushNow(force: Bool) async {
        guard !appUnknown else { return }
        let now = deps.clock.now()
        if !force, let retryAt, retryAt > now {
            scheduleFlush(after: retryAt.timeIntervalSince(now))
            return
        }
        for _ in 0..<Self.batchesPerFlush {
            let (events, dropped) = deps.queue.pending(now: deps.clock.now())
            if dropped > 0 {
                deps.log.info("\(dropped) queued events dropped (older than 7 days, over the cap, or unreadable)")
            }
            let batch = EventBatch(events)
            if batch.isEmpty {
                return
            }
            guard await sendBatch(batch) else {
                return
            }
        }
        // More than a flush's worth: carry on shortly.
        scheduleFlush(after: Self.flushDebounce)
    }

    /// Sends one batch; true when it is settled (sent, or dropped as
    /// refused) and the next may go.
    private func sendBatch(_ batch: EventBatch) async -> Bool {
        let creds: SDKCredentials
        var req = batch.request
        do {
            creds = try credentials()
            guard creds.installToken != nil else {
                return false // after the install is created (reportNow flushes)
            }
            req.installID = try installId()
        } catch {
            return false // the Keychain: the next foreground flushes
        }
        do {
            let res = try await deps.transport.trackEvents(req, creds)
            deps.queue.remove(batch.ids)
            flushFailures = 0
            retryAt = nil
            if !res.rejected.isEmpty {
                // Refused by position: dropped, never retried. Reasons
                // carry no ids.
                let reasons = Set(res.rejected.map(\.reason)).sorted().joined(separator: "; ")
                deps.log.error("\(res.rejected.count) events refused by SNS and dropped: \(reasons)")
            }
            return true
        } catch SDKError.rejected(let message) {
            // The whole batch refused (malformed): retrying can't help.
            deps.queue.remove(batch.ids)
            deps.log.error("an event batch was refused by SNS and dropped: \(message)")
            return true
        } catch SDKError.unauthenticated(let message, let reason) {
            if refused(message, reason: reason, hadToken: true) {
                // A new install; events about the old install's deliveries
                // will be refused by position and dropped.
                try? await reportNow(force: true)
            }
            backOff()
            return false
        } catch {
            deps.log.error("events not sent: \(Self.describe(error))")
            backOff()
            return false
        }
    }

    private func backOff() {
        flushFailures += 1
        let delay = Backoff.delay(afterFailures: flushFailures)
        retryAt = deps.clock.now().addingTimeInterval(delay)
        scheduleFlush(after: delay)
    }
}
