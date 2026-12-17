import Connect
import Foundation
@testable import SNS
import SNSProto
import XCTest

/// Refusal reasons as sns-api sends them (APL-759): a google.rpc.ErrorInfo
/// detail in the sns.appleby.cloud domain.
final class TransportTests: XCTestCase {
    /// A Connect error body as connect-go writes it.
    static func refusal(_ message: String, code: String = "unauthenticated",
                        infos: [(reason: String, domain: String)]) throws -> ConnectError {
        let details: [[String: String]] = try infos.map { info in
            var detail = Google_Rpc_ErrorInfo()
            detail.reason = info.reason
            detail.domain = info.domain
            let value = try detail.serializedData().base64EncodedString().replacingOccurrences(of: "=", with: "")
            return ["type": "google.rpc.ErrorInfo", "value": value]
        }
        let body = try JSONSerialization.data(withJSONObject: ["code": code, "message": message, "details": details])
        return ConnectError.from(code: .unauthenticated, headers: nil, trailers: nil, source: body)
    }

    func testReasonIsReadFromErrorInfo() throws {
        let err = try Self.refusal(FakeSNS.msgBadToken, infos: [("INSTALL_TOKEN_INVALID", "sns.appleby.cloud")])
        XCTAssertEqual(ConnectTransport.map(err), .unauthenticated(FakeSNS.msgBadToken, reason: .installTokenInvalid))
    }

    func testOtherDomainsAndNoDetailsGiveNoReason() throws {
        let foreign = try Self.refusal("nope", infos: [("INSTALL_TOKEN_INVALID", "example.com")])
        XCTAssertEqual(ConnectTransport.map(foreign), .unauthenticated("nope", reason: nil))
        let legacy = try Self.refusal(FakeSNS.msgKnown, infos: [])
        XCTAssertEqual(ConnectTransport.map(legacy), .unauthenticated(FakeSNS.msgKnown, reason: nil),
                       "an sns-api from before the codes: the message alone")
        let mixed = try Self.refusal("x", infos: [("OTHER", "example.com"), ("APP_UNKNOWN", "sns.appleby.cloud")])
        XCTAssertEqual(ConnectTransport.map(mixed), .unauthenticated("x", reason: .appUnknown))
    }

    func testUnknownCodesAreKept() throws {
        let err = try Self.refusal("new", infos: [("SOMETHING_NEW", "sns.appleby.cloud")])
        XCTAssertEqual(ConnectTransport.map(err), .unauthenticated("new", reason: RefusalReason(rawValue: "SOMETHING_NEW")))
    }

    /// The constants are sns-proto's SdkErrorReason names without the prefix.
    func testReasonsMatchTheProto() {
        let ours: [Sns_V1_SdkErrorReason: RefusalReason] = [
            .credentialsRequired: .credentialsRequired, .installTokenRequired: .installTokenRequired,
            .installTokenInvalid: .installTokenInvalid, .installExists: .installExists,
            .installMismatch: .installMismatch, .appUnknown: .appUnknown, .appMismatch: .appMismatch,
            .originRefused: .originRefused, .identityTokenRefused: .identityTokenRefused,
            .rateLimited: .rateLimited,
        ]
        // The generated case is the proto name, prefix dropped, in camelCase.
        func protoName(_ value: Sns_V1_SdkErrorReason) -> String {
            String(describing: value).map { $0.isUppercase ? "_\($0)" : $0.uppercased() }.joined()
        }
        let values = Sns_V1_SdkErrorReason.allCases.filter { $0 != .unspecified }
        XCTAssertEqual(values.count, ours.count, "a new SdkErrorReason needs a RefusalReason")
        for value in values {
            XCTAssertEqual(ours[value]?.rawValue, protoName(value), "\(value) has a RefusalReason")
        }
        XCTAssertEqual(protoName(.installTokenInvalid), "INSTALL_TOKEN_INVALID")
    }
}
