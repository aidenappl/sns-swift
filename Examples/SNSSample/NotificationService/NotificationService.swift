import SNS

/// The whole notification service extension: SNS does the work (media,
/// buttons, badge, receipts, communication notifications). It only needs
/// the App Group it shares with the app.
final class NotificationService: SNSNotificationService {
    override var appGroup: String? { SampleConfig.appGroup }
}

enum SampleConfig {
    static let appGroup = "group.cloud.appleby.sns.sample"
}
