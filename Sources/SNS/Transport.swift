import Connect
import Foundation
#if canImport(SNSProto)
import SNSProto // SwiftPM. CocoaPods compiles the generated code into SNS itself.
#endif

/// The device API's credentials, sent outside the messages: `X-SNS-App`
/// always, and `Authorization: Bearer sni_…` once the install has a token.
public struct SDKCredentials: Sendable {
    public var appId: String
    public var installToken: String?
}

/// Why SNS refused a device API call: sns-proto's `SdkErrorReason`, as it
/// travels in the refusal's `google.rpc.ErrorInfo` (APL-759). SNS only ever
/// adds codes, so an unknown one is kept as is (and treated like no code
/// the SDK acts on).
public struct RefusalReason: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    /// No usable device credential (no install token or app id, or a token
    /// that isn't an `sni_` one).
    public static let credentialsRequired = RefusalReason(rawValue: "CREDENTIALS_REQUIRED")
    /// The call needs the install's token.
    public static let installTokenRequired = RefusalReason(rawValue: "INSTALL_TOKEN_REQUIRED")
    /// The install token is unknown or no longer valid.
    public static let installTokenInvalid = RefusalReason(rawValue: "INSTALL_TOKEN_INVALID")
    /// The install id is SNS's already and can't be claimed without its token.
    public static let installExists = RefusalReason(rawValue: "INSTALL_EXISTS")
    /// The install id isn't the token's install.
    public static let installMismatch = RefusalReason(rawValue: "INSTALL_MISMATCH")
    /// SNS doesn't know the app id.
    public static let appUnknown = RefusalReason(rawValue: "APP_UNKNOWN")
    /// The app id isn't the install token's app.
    public static let appMismatch = RefusalReason(rawValue: "APP_MISMATCH")
    /// A browser origin the app doesn't allow.
    public static let originRefused = RefusalReason(rawValue: "ORIGIN_REFUSED")
    /// Identify's identity token was refused.
    public static let identityTokenRefused = RefusalReason(rawValue: "IDENTITY_TOKEN_REFUSED")
    /// Too many requests: wait and retry.
    public static let rateLimited = RefusalReason(rawValue: "RATE_LIMITED")

    /// The `google.rpc.ErrorInfo` domain SNS's reasons come in.
    public static let domain = "sns.appleby.cloud"
}

/// A device API call that failed.
public enum SDKError: Error, Equatable, Sendable {
    /// The credentials were refused (401 / Unauthenticated), with SNS's
    /// explanation (an unknown app id, an install id SNS already knows, a
    /// lost install token, …) and, from sns-api versions that send one, its
    /// stable reason code. `SNSCore.refused` decides what follows, on the
    /// code when there is one and on the explanation otherwise.
    case unauthenticated(String, reason: RefusalReason?)
    /// The Keychain can't be read (before the device's first unlock): the
    /// call waits for a later launch or foreground.
    case keychainUnavailable
    /// SNS doesn't know the app id given to `SNS.configure`: nothing is sent
    /// until the app is configured with the right one.
    case unknownApp
    /// The request itself was refused (400 / InvalidArgument and the like):
    /// retrying the same request will not help.
    case rejected(String)
    /// Network, timeouts, 429 and 5xx: retry later.
    case unavailable(String)
    /// The SDK was used before `SNS.configure`, or without what the call
    /// needs (an identity token with no `sub`, …).
    case misuse(String)
}

/// sns.v1.SdkService, as the core calls it. `ConnectTransport` speaks
/// Connect to SNS; tests use a fake.
public protocol SDKTransport: Sendable {
    func reportState(_ req: Sns_V1_ReportStateRequest, _ creds: SDKCredentials) async throws -> Sns_V1_ReportStateResponse
    func upsertSubscription(_ req: Sns_V1_UpsertSubscriptionRequest, _ creds: SDKCredentials) async throws
        -> Sns_V1_UpsertSubscriptionResponse
    func identify(_ req: Sns_V1_IdentifyRequest, _ creds: SDKCredentials) async throws
    func logout(_ req: Sns_V1_LogoutRequest, _ creds: SDKCredentials) async throws
    func trackEvents(_ req: Sns_V1_TrackEventsRequest, _ creds: SDKCredentials) async throws -> Sns_V1_TrackEventsResponse
    func resetBadge(_ req: Sns_V1_ResetBadgeRequest, _ creds: SDKCredentials) async throws
}

/// SdkService over the Connect protocol (binary protobuf), with URLSession.
public final class ConnectTransport: SDKTransport {
    private let client: Sns_V1_SdkServiceClient

    public init(baseURL: URL, timeout: TimeInterval = 30) {
        let config = ProtocolClientConfig(
            host: baseURL.absoluteString,
            networkProtocol: .connect,
            codec: ProtoCodec(),
            timeout: timeout
        )
        client = Sns_V1_SdkServiceClient(client: ProtocolClient(httpClient: URLSessionHTTPClient(), config: config))
    }

    private func headers(_ creds: SDKCredentials) -> Headers {
        var headers: Headers = ["X-SNS-App": [creds.appId]]
        if let token = creds.installToken {
            headers["Authorization"] = ["Bearer " + token]
        }
        return headers
    }

    private func unwrap<T>(_ res: ResponseMessage<T>) throws -> T {
        switch res.result {
        case .success(let message):
            return message
        case .failure(let err):
            throw Self.map(err)
        }
    }

    /// Maps a Connect error. The message is SNS's explanation, which never
    /// carries a credential; the reason is SNS's `ErrorInfo` detail, if any.
    static func map(_ err: ConnectError) -> SDKError {
        switch err.code {
        case .unauthenticated:
            return .unauthenticated(err.message ?? "unauthenticated", reason: reason(err))
        case .invalidArgument, .permissionDenied, .notFound, .failedPrecondition, .alreadyExists, .outOfRange,
             .unimplemented:
            return .rejected(err.message ?? "\(err.code)")
        default:
            return .unavailable(err.message ?? "\(err.code)")
        }
    }

    /// SNS's refusal reason: the `google.rpc.ErrorInfo` detail in SNS's
    /// domain. nil from an sns-api that predates the codes.
    static func reason(_ err: ConnectError) -> RefusalReason? {
        let infos: [Google_Rpc_ErrorInfo] = err.unpackedDetails()
        guard let info = infos.first(where: { $0.domain == RefusalReason.domain && !$0.reason.isEmpty }) else {
            return nil
        }
        return RefusalReason(rawValue: info.reason)
    }

    public func reportState(_ req: Sns_V1_ReportStateRequest, _ creds: SDKCredentials) async throws
        -> Sns_V1_ReportStateResponse {
        try unwrap(await client.reportState(request: req, headers: headers(creds)))
    }

    public func upsertSubscription(_ req: Sns_V1_UpsertSubscriptionRequest, _ creds: SDKCredentials) async throws
        -> Sns_V1_UpsertSubscriptionResponse {
        try unwrap(await client.upsertSubscription(request: req, headers: headers(creds)))
    }

    public func identify(_ req: Sns_V1_IdentifyRequest, _ creds: SDKCredentials) async throws {
        _ = try unwrap(await client.identify(request: req, headers: headers(creds)))
    }

    public func logout(_ req: Sns_V1_LogoutRequest, _ creds: SDKCredentials) async throws {
        _ = try unwrap(await client.logout(request: req, headers: headers(creds)))
    }

    public func trackEvents(_ req: Sns_V1_TrackEventsRequest, _ creds: SDKCredentials) async throws
        -> Sns_V1_TrackEventsResponse {
        try unwrap(await client.trackEvents(request: req, headers: headers(creds)))
    }

    public func resetBadge(_ req: Sns_V1_ResetBadgeRequest, _ creds: SDKCredentials) async throws {
        _ = try unwrap(await client.resetBadge(request: req, headers: headers(creds)))
    }
}
