import Foundation
@testable import SNS
import SNSProto
import XCTest

final class CoreTests: XCTestCase {
    func testFirstLaunchCreatesInstallAndStoresToken() async throws {
        let env = Harness()
        await env.core.start()

        let reports = env.sns.calls("ReportState")
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(reports[0].creds.installToken, "the creating report has no token")
        XCTAssertEqual(reports[0].creds.appId, "sns_test_app")
        let req = try XCTUnwrap(reports[0].message as? Sns_V1_ReportStateRequest)
        XCTAssertEqual(req.platform, .ios)
        XCTAssertEqual(req.device.model, "iPhone17,1")
        XCTAssertEqual(req.device.sdkVersion, "0.1.0-test")
        XCTAssertEqual(req.device.timezone, "America/Los_Angeles")
        XCTAssertEqual(req.vendorID, "00000000-0000-4000-8000-00000000f00d")
        XCTAssertEqual(req.permission.status, .notDetermined)
        XCTAssertEqual(env.secure.string(for: SNSCore.Key.installToken), "sni_test_1")
        XCTAssertEqual(env.secure.string(for: SNSCore.Key.installId), req.installID)
        XCTAssertEqual(env.device.registrations, 0, "no push registration without permission")
    }

    func testReinstallKeepsInstallIdAndToken() async throws {
        let secure = MemorySecureStore()
        let store = MemoryStore()
        let first = Harness(secure: secure, store: store)
        await first.core.start()
        let installId = try XCTUnwrap(secure.string(for: SNSCore.Key.installId))

        // A reinstall wipes defaults but not the Keychain.
        store.wipe()
        let second = Harness(secure: secure, store: store)
        // SNS has the install, with the token the Keychain kept.
        let token = try XCTUnwrap(secure.string(for: SNSCore.Key.installToken))
        second.sns.seed(installId, token: token)
        await second.core.start()

        let reports = second.sns.calls("ReportState")
        XCTAssertEqual(reports.count, 1)
        let req = try XCTUnwrap(reports[0].message as? Sns_V1_ReportStateRequest)
        XCTAssertEqual(req.installID, installId, "the install id survives a reinstall")
        XCTAssertEqual(reports[0].creds.installToken, token)
        XCTAssertTrue(second.lines.all.contains { $0.contains("reinstall detected") })
    }

    func testRefusedInstallStartsANewOne() async throws {
        let env = Harness()
        // The Keychain kept an install id but lost its token; SNS knows it.
        env.secure.set("11111111-1111-4111-8111-111111111111", for: SNSCore.Key.installId)
        env.sns.knownInstall("11111111-1111-4111-8111-111111111111")
        await env.core.start()

        let reports = env.sns.calls("ReportState")
        XCTAssertEqual(reports.count, 2)
        let retry = try XCTUnwrap(reports[1].message as? Sns_V1_ReportStateRequest)
        XCTAssertNotEqual(retry.installID, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(env.secure.string(for: SNSCore.Key.installId), retry.installID)
        XCTAssertNotNil(env.secure.string(for: SNSCore.Key.installToken))
    }

    func testSessionsAreReportedOnBackground() async throws {
        let env = Harness()
        await env.core.start()
        await env.core.foreground()
        env.clock.advance(95)
        await env.core.background()

        let reports = env.sns.calls("ReportState")
        let last = try XCTUnwrap(reports.last?.message as? Sns_V1_ReportStateRequest)
        XCTAssertEqual(last.sessions.count, 1)
        XCTAssertEqual(last.sessions[0].durationSeconds, 95)
        XCTAssertEqual(last.sessions[0].startedAt.date, Date(timeIntervalSince1970: 1_800_000_000))
        let id = try XCTUnwrap(UUID(uuidString: last.sessions[0].id))
        XCTAssertEqual(id.uuid.6 >> 4, 7, "session ids are UUIDv7")
        XCTAssertEqual(reports.last?.creds.installToken, "sni_test_1")

        // Sent once: the next report has none.
        await env.core.foreground()
        await env.core.report(force: true)
        let after = try XCTUnwrap(env.sns.calls("ReportState").last?.message as? Sns_V1_ReportStateRequest)
        XCTAssertTrue(after.sessions.isEmpty)
    }

    func testFailedReportKeepsSessionsForLater() async throws {
        let env = Harness()
        await env.core.start()
        await env.core.foreground()
        env.clock.advance(10)
        env.sns.failures = [.unavailable("offline")]
        await env.core.background()
        XCTAssertTrue(env.lines.all.contains("state report failed: unavailable: offline"))

        await env.core.foreground()
        let req = try XCTUnwrap(env.sns.calls("ReportState").last?.message as? Sns_V1_ReportStateRequest)
        XCTAssertEqual(req.sessions.count, 1)
    }

    func testStaleSessionsAreDropped() async throws {
        let env = Harness()
        await env.core.start()
        await env.core.foreground()
        env.clock.advance(10)
        env.sns.failures = [.unavailable("offline")]
        await env.core.background()
        env.clock.advance(SNSCore.sessionMaxAge + 60)
        await env.core.report(force: true)
        let req = try XCTUnwrap(env.sns.calls("ReportState").last?.message as? Sns_V1_ReportStateRequest)
        XCTAssertTrue(req.sessions.isEmpty)
    }

    func testUnchangedStateIsNotReportedAgain() async throws {
        let env = Harness()
        await env.core.start()
        await env.core.report(force: false)
        XCTAssertEqual(env.sns.calls("ReportState").count, 1)

        env.device.permissionState = PermissionSnapshot(status: .denied)
        await env.core.report(force: false)
        XCTAssertEqual(env.sns.calls("ReportState").count, 2, "a permission change is reported")
    }

    func testPermissionAndPushToken() async throws {
        let env = Harness()
        await env.core.start()
        let result = try await env.core.requestPermission(provisional: true)
        XCTAssertEqual(result.status, .provisional)
        XCTAssertEqual(env.device.registrations, 1)
        let report = try XCTUnwrap(env.sns.calls("ReportState").last?.message as? Sns_V1_ReportStateRequest)
        XCTAssertEqual(report.permission.status, .provisional)
        XCTAssertEqual(report.permission.settings["alert"], .enabled)

        await env.core.registerToken(Data([0xAB, 0x01, 0xFF]))
        let upserts = env.sns.calls("UpsertSubscription")
        XCTAssertEqual(upserts.count, 1)
        let req = try XCTUnwrap(upserts[0].message as? Sns_V1_UpsertSubscriptionRequest)
        XCTAssertEqual(req.token, "ab01ff")
        XCTAssertEqual(req.tokenKind, .apnsDevice)
        XCTAssertEqual(req.environment, .sandbox)
        XCTAssertFalse(req.hasOptedIn, "opt-in is not sent until the app sets it")

        // The same token again (every launch) is not re-sent.
        await env.core.registerToken(Data([0xAB, 0x01, 0xFF]))
        XCTAssertEqual(env.sns.calls("UpsertSubscription").count, 1)
    }

    func testTokenBeforeInstallIsSentAfterIt() async throws {
        let env = Harness()
        env.sns.failures = [.unavailable("offline")]
        await env.core.start() // the install isn't created
        await env.core.registerToken(Data([0x01]))
        XCTAssertTrue(env.sns.calls("UpsertSubscription").isEmpty)

        await env.core.report(force: true) // creates it, then upserts
        XCTAssertEqual(env.sns.calls("UpsertSubscription").count, 1)
    }

    func testOptOutAndIn() async throws {
        let env = Harness()
        await env.core.start()
        await env.core.registerToken(Data([0x02]))
        try await env.core.setOptIn(false)
        let out = try XCTUnwrap(env.sns.calls("UpsertSubscription").last?.message as? Sns_V1_UpsertSubscriptionRequest)
        XCTAssertTrue(out.hasOptedIn)
        XCTAssertFalse(out.optedIn)
        let optedIn = await env.core.optedIn
        XCTAssertEqual(optedIn, false)

        try await env.core.setOptIn(true)
        let back = try XCTUnwrap(env.sns.calls("UpsertSubscription").last?.message as? Sns_V1_UpsertSubscriptionRequest)
        XCTAssertTrue(back.optedIn)
        XCTAssertEqual(env.sns.calls("UpsertSubscription").count, 3)
    }

    func testIdentifyAndLogout() async throws {
        let env = Harness()
        await env.core.start()
        let token = Self.jwt(sub: "user-42")
        try await env.core.identify(identityToken: token)
        let identify = try XCTUnwrap(env.sns.calls("Identify").first?.message as? Sns_V1_IdentifyRequest)
        XCTAssertEqual(identify.externalID, "user-42")
        XCTAssertEqual(identify.identityToken, token)
        XCTAssertEqual(env.sns.calls("Identify").first?.creds.installToken, "sni_test_1")

        try await env.core.logout()
        XCTAssertEqual(env.sns.calls("Logout").count, 1)

        do {
            try await env.core.identify(identityToken: "not-a-jwt")
            XCTFail("expected misuse")
        } catch SDKError.misuse {}
    }

    func testIdentifyCreatesTheInstallFirst() async throws {
        let env = Harness()
        try await env.core.identify(identityToken: Self.jwt(sub: "user-1"))
        XCTAssertEqual(env.sns.calls("ReportState").count, 1)
        XCTAssertEqual(env.sns.calls("Identify").count, 1)
    }

    func testResetBadge() async throws {
        let env = Harness()
        await env.core.start()
        await env.core.resetBadge()
        XCTAssertEqual(env.device.badge, 0)
        XCTAssertEqual(env.sns.calls("ResetBadge").count, 1)
    }

    func testRegistersForPushAtLaunchWhenPermitted() async {
        let env = Harness()
        env.device.permissionState = PermissionSnapshot(status: .authorized)
        await env.core.start()
        XCTAssertEqual(env.device.registrations, 1)
    }

    func testLogsNeverCarryIdsOrTokens() async throws {
        let env = Harness()
        env.secure.set("11111111-1111-4111-8111-111111111111", for: SNSCore.Key.installId)
        env.sns.knownInstall("11111111-1111-4111-8111-111111111111")
        await env.core.start()
        await env.core.registerToken(Data([0xAB, 0xCD]))
        env.sns.failures = [.unavailable("offline")]
        try? await env.core.identify(identityToken: Self.jwt(sub: "user-42"))

        let installId = try XCTUnwrap(env.secure.string(for: SNSCore.Key.installId))
        let secrets = ["11111111", installId, "sni_test", "abcd", "user-42", "f00d"]
        for line in env.lines.all {
            for secret in secrets {
                XCTAssertFalse(line.contains(secret), "log line leaks a value: \(line)")
            }
        }
        XCTAssertFalse(env.lines.all.isEmpty)
    }

    func testUUIDv7() {
        let date = Date(timeIntervalSince1970: 1_800_000_000.123)
        let first = UUIDv7.make(at: date)
        let later = UUIDv7.make(at: date.addingTimeInterval(1))
        XCTAssertEqual(first.uuid.6 >> 4, 7)
        XCTAssertEqual(first.uuid.8 >> 6, 0b10)
        XCTAssertLessThan(first.uuidString.lowercased(), later.uuidString.lowercased())
        let millis = [first.uuid.0, first.uuid.1, first.uuid.2, first.uuid.3, first.uuid.4, first.uuid.5]
            .reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        XCTAssertEqual(millis, 1_800_000_000_123)
    }

    /// An unsigned JWT-shaped token: SNS verifies identity tokens, the SDK
    /// only reads `sub`. Built at run time, never a realistic credential.
    static func jwt(sub: String) -> String {
        func b64(_ json: String) -> String {
            Data(json.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return [b64(#"{"alg":"none"}"#), b64(#"{"sub":"\#(sub)"}"#), "sig"].joined(separator: ".")
    }
}
