import Foundation
@testable import SNS
import SNSProto
import XCTest

/// A locked Keychain and refused installs: neither may mint install ids
/// SNS then has to forget. The refusals carry sns-api's reason codes
/// (APL-759); `LegacyRefusalTests` runs them again without, as older
/// sns-api builds answer.
class InstallRecoveryTests: XCTestCase {
    /// Whether the fake SNS sends reason codes with its refusals.
    var sendReasons: Bool { true }

    func harness(secure: MemorySecureStore = MemorySecureStore(), store: MemoryStore = MemoryStore(),
                 appId: String = "sns_test_app") -> Harness {
        let env = Harness(secure: secure, store: store, appId: appId)
        env.sns.sendReasons = sendReasons
        return env
    }

    // MARK: - Keychain before first unlock

    func testLockedKeychainNeitherMintsNorReports() async throws {
        let env = Harness()
        env.secure.locked = true
        await env.core.start()

        XCTAssertTrue(env.sns.calls("ReportState").isEmpty, "nothing is sent without the Keychain")
        XCTAssertNil(env.secure.peek(SNSCore.Key.installId), "no install id is minted")
        XCTAssertTrue(env.lines.all.contains { $0.contains("Keychain unavailable") })

        // Unlocked: the next foreground creates the install.
        env.secure.locked = false
        await env.core.foreground()
        XCTAssertEqual(env.sns.calls("ReportState").count, 1)
        XCTAssertNotNil(env.secure.peek(SNSCore.Key.installToken))
    }

    func testLockedKeychainKeepsTheExistingInstall() async throws {
        let env = Harness()
        await env.core.start()
        let installId = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))
        await env.core.foreground()

        env.secure.locked = true
        await env.core.report(force: true)
        env.clock.advance(30)
        await env.core.background() // the session waits
        XCTAssertEqual(env.sns.calls("ReportState").count, 1, "no report while locked")
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installId), installId)

        env.secure.locked = false
        await env.core.foreground()
        XCTAssertEqual(env.sns.calls("ReportState").count, 2)
        let req = try XCTUnwrap(env.sns.calls("ReportState").last?.message as? Sns_V1_ReportStateRequest)
        XCTAssertEqual(req.installID, installId)
        XCTAssertEqual(req.sessions.count, 1)
        XCTAssertEqual(env.sns.calls("ReportState").last?.creds.installToken, "sni_test_1")
    }

    func testLockedKeychainDefersThePushSubscription() async throws {
        let env = Harness()
        await env.core.start()
        env.secure.locked = true
        await env.core.registerToken(Data([0x0A]))
        XCTAssertTrue(env.sns.calls("UpsertSubscription").isEmpty)

        env.secure.locked = false
        await env.core.foreground()
        XCTAssertEqual(env.sns.calls("UpsertSubscription").count, 1)
    }

    func testLockedKeychainFailsIdentify() async throws {
        let env = Harness()
        await env.core.start()
        env.secure.locked = true
        do {
            try await env.core.identify(identityToken: CoreTests.jwt(sub: "user-1"))
            XCTFail("expected keychainUnavailable")
        } catch SDKError.keychainUnavailable {}
        XCTAssertTrue(env.sns.calls("Identify").isEmpty)
    }

    // MARK: - Refusals

    func testUnknownAppIsAConfigurationErrorNotAReset() async throws {
        let env = harness(appId: "sns_test_wrong")
        await env.core.start()
        let installId = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))

        await env.core.foreground()
        await env.core.background()
        XCTAssertEqual(env.sns.calls("ReportState").count, 1, "nothing more is sent after an unknown app")
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installId), installId, "the install id is kept")
        XCTAssertEqual(env.lines.all.filter { $0.contains("doesn't know this app id") }.count, 1)
        XCTAssertFalse(env.lines.all.contains { $0.contains("starting a new install") })

        do {
            try await env.core.identify(identityToken: CoreTests.jwt(sub: "user-1"))
            XCTFail("expected unknownApp")
        } catch SDKError.unknownApp {}
    }

    func testKnownInstallIdResetsOncePerProcess() async throws {
        let env = harness()
        env.sns.everyIdKnown = true
        await env.core.start()
        XCTAssertEqual(env.sns.calls("ReportState").count, 2, "one reset, one retry")
        let afterReset = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))

        await env.core.report(force: true)
        await env.core.report(force: true)
        XCTAssertEqual(env.sns.calls("ReportState").count, 4, "no retries after the reset")
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installId), afterReset, "no second new install id")
        XCTAssertEqual(env.lines.all.filter { $0.contains("starting a new install") }.count, 1)

        // A new process may try again.
        let next = harness(secure: env.secure, store: env.store)
        await next.core.start()
        XCTAssertEqual(next.sns.calls("ReportState").count, 1)
        XCTAssertNotNil(env.secure.peek(SNSCore.Key.installToken))
    }

    func testRefusedInstallTokenStartsANewInstall() async throws {
        let env = harness()
        await env.core.start()
        let oldId = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))
        env.sns.seed(oldId, token: "sni_test_revoked") // the stored token no longer opens it

        do {
            try await env.core.identify(identityToken: CoreTests.jwt(sub: "user-1"))
            XCTFail("expected unauthenticated")
        } catch SDKError.unauthenticated {}
        let newId = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))
        XCTAssertNotEqual(newId, oldId)
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installToken), "sni_test_2", "the new install was created")

        // The app's retry succeeds on the new install.
        try await env.core.identify(identityToken: CoreTests.jwt(sub: "user-1"))
        let identify = try XCTUnwrap(env.sns.calls("Identify").last?.message as? Sns_V1_IdentifyRequest)
        XCTAssertEqual(identify.installID, newId)
    }

    func testRefusedPushSubscriptionTokenStartsANewInstall() async throws {
        let env = harness()
        await env.core.start()
        let oldId = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))
        env.sns.seed(oldId, token: "sni_test_revoked")

        await env.core.registerToken(Data([0x0B]))
        let upserts = env.sns.calls("UpsertSubscription")
        XCTAssertEqual(upserts.count, 2, "refused, then sent for the new install")
        let last = try XCTUnwrap(upserts.last?.message as? Sns_V1_UpsertSubscriptionRequest)
        XCTAssertNotEqual(last.installID, oldId)
        XCTAssertEqual(upserts.last?.creds.installToken, "sni_test_2")
    }

    func testRefusedIdentityTokenKeepsTheInstall() async throws {
        let env = harness()
        await env.core.start()
        let installId = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))
        env.sns.refuseIdentity = true

        do {
            try await env.core.identify(identityToken: CoreTests.jwt(sub: "user-1"))
            XCTFail("expected unauthenticated")
        } catch SDKError.unauthenticated(let message, let reason) {
            XCTAssertTrue(message.hasPrefix("identity token refused"))
            XCTAssertEqual(reason, sendReasons ? .identityTokenRefused : nil)
        }
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installId), installId)
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installToken), "sni_test_1")
        XCTAssertEqual(env.sns.calls("ReportState").count, 1)
    }

    // MARK: - Reason codes (APL-759)

    /// With a code, the code decides: reworded messages don't matter.
    func testReasonCodeDecidesNotTheMessage() async throws {
        let env = harness()
        await env.core.start()
        let oldId = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))

        // The old reset message, but SNS says the identity token was refused.
        env.sns.failures = [.unauthenticated(FakeSNS.msgBadToken, reason: .identityTokenRefused)]
        do {
            try await env.core.identify(identityToken: CoreTests.jwt(sub: "user-1"))
            XCTFail("expected unauthenticated")
        } catch SDKError.unauthenticated {}
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installId), oldId, "no reset on an identity token refusal")

        // New wording SNS might use some day: the code still resets.
        env.sns.failures = [.unauthenticated("reworded: this token is not valid", reason: .installTokenInvalid)]
        do {
            try await env.core.identify(identityToken: CoreTests.jwt(sub: "user-1"))
            XCTFail("expected unauthenticated")
        } catch SDKError.unauthenticated {}
        XCTAssertNotEqual(env.secure.peek(SNSCore.Key.installId), oldId, "a refused install token resets")
        XCTAssertEqual(env.lines.all.filter { $0.contains("starting a new install") }.count, 1)
    }

    /// A code this SDK doesn't know never resets, whatever the message says.
    func testUnknownReasonCodeNeverResets() async throws {
        let env = harness()
        await env.core.start()
        let installId = try XCTUnwrap(env.secure.peek(SNSCore.Key.installId))
        env.sns.failures = [.unauthenticated(FakeSNS.msgBadToken, reason: RefusalReason(rawValue: "SOMETHING_NEW"))]
        do {
            try await env.core.identify(identityToken: CoreTests.jwt(sub: "user-1"))
            XCTFail("expected unauthenticated")
        } catch SDKError.unauthenticated(_, let reason) {
            XCTAssertEqual(reason?.rawValue, "SOMETHING_NEW")
        }
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installId), installId)
        XCTAssertEqual(env.secure.peek(SNSCore.Key.installToken), "sni_test_1")
    }

    /// APP_UNKNOWN is a configuration error even when the message changes.
    func testAppUnknownCodeIsAConfigurationError() async throws {
        let env = harness()
        env.sns.failures = [.unauthenticated("reworded", reason: .appUnknown)]
        await env.core.start()
        XCTAssertEqual(env.lines.all.filter { $0.contains("doesn't know this app id") }.count, 1)
        XCTAssertFalse(env.lines.all.contains { $0.contains("starting a new install") })
        await env.core.foreground()
        XCTAssertEqual(env.sns.calls("ReportState").count, 1, "nothing more is sent")
    }
}

/// The refusal tests against an sns-api that sends no reason codes: the
/// SDK falls back to the message text (sns-swift#3's rules).
final class LegacyRefusalTests: InstallRecoveryTests {
    override var sendReasons: Bool { false }

    // The code-only tests mean nothing without codes.
    override func testReasonCodeDecidesNotTheMessage() async throws {}
    override func testUnknownReasonCodeNeverResets() async throws {}
    override func testAppUnknownCodeIsAConfigurationError() async throws {}
}
