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

/// A device API call that failed.
public enum SDKError: Error, Equatable, Sendable {
    /// The credentials were refused (401 / Unauthenticated), with SNS's
    /// explanation: an unknown app id, an install id SNS already knows, or a
    /// lost install token. `SNSCore.refused` decides what follows.
    case unauthenticated(String)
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
    /// carries a credential.
    static func map(_ err: ConnectError) -> SDKError {
        switch err.code {
        case .unauthenticated:
            return .unauthenticated(err.message ?? "unauthenticated")
        case .invalidArgument, .permissionDenied, .notFound, .failedPrecondition, .alreadyExists, .outOfRange,
             .unimplemented:
            return .rejected(err.message ?? "\(err.code)")
        default:
            return .unavailable(err.message ?? "\(err.code)")
        }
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
