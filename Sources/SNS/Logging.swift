import Foundation
import os

/// The SDK's log. Messages are fixed text plus an error's kind and SNS's
/// explanation: never an install id, install token, push token, identity
/// token, vendor id or user id. Apps may route it with `SNSOptions.logHandler`.
struct SNSLog: Sendable {
    enum Level: Sendable { case info, error }

    let handler: @Sendable (Level, String) -> Void

    static let system: SNSLog = {
        let logger = Logger(subsystem: "cloud.appleby.sns", category: "SNS")
        return SNSLog { level, message in
            switch level {
            case .info: logger.info("\(message, privacy: .public)")
            case .error: logger.error("\(message, privacy: .public)")
            }
        }
    }()

    func info(_ message: String) { handler(.info, message) }
    func error(_ message: String) { handler(.error, message) }
}
