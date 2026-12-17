# CocoaPods spec for apps that can't use SwiftPM, such as bare React Native
# apps and their notification service extensions (APL-619). It is not on
# CocoaPods trunk: consume it from this repo at a tag.
#
#   pod 'SNS', :git => 'https://github.com/aidenappl/sns-swift.git', :tag => 'v0.1.0'
#   # Connect-Swift's last trunk release (1.2.1) predates what SNS's generated
#   # client needs; take 1.2.3 from its repo.
#   pod 'Connect-Swift', :git => 'https://github.com/connectrpc/connect-swift.git', :tag => '1.2.3'
#
# SNS here is sns.appleby.cloud, appleby.cloud's push notification service.
# It is not AWS SNS. README.md "CocoaPods" has the app and extension setup.
#
# Keep in step with Package.swift: the same sources, with the generated
# client (Sources/SNSProto) compiled into the SNS module itself. s.version
# must equal SNS.sdkVersion (PodspecTests checks it).
Pod::Spec.new do |s|
  s.name         = 'SNS'
  s.version      = '0.1.0'
  s.summary      = "iOS SDK for SNS (sns.appleby.cloud), appleby.cloud's push notification service. Not AWS SNS."
  s.description  = <<~DESC
    Registers the device with SNS (sns.appleby.cloud), keeps its push
    subscription and identity current, records notification receipts,
    opens, actions and outcomes, and gives notification service extensions
    rich media, buttons and badges (SNSNotificationService).
  DESC
  s.homepage     = 'https://github.com/aidenappl/sns-swift'
  s.license      = { :type => 'MIT', :file => 'LICENSE' }
  s.author       = 'Aiden Appleby'
  s.source       = { :git => 'https://github.com/aidenappl/sns-swift.git', :tag => "v#{s.version}" }

  s.module_name   = 'SNS'
  s.swift_versions = ['5.0']
  s.ios.deployment_target = '15.0'

  # SNS is extension-safe (the sample's extension builds it with this on), so
  # one build serves both the app and its notification service extension.
  s.pod_target_xcconfig = { 'APPLICATION_EXTENSION_API_ONLY' => 'YES' }

  # `pod 'SNS'` is the whole SDK, like the SwiftPM product. An app with no
  # notification service extension may take `pod 'SNS/Core'` alone.
  s.default_subspecs = 'Core', 'NotificationService'

  s.subspec 'Core' do |core|
    core.source_files = 'Sources/SNSProto/*.swift', 'Sources/SNS/*.swift'
    core.resource_bundles = { 'SNS_Privacy' => ['Sources/SNS/PrivacyInfo.xcprivacy'] }
    core.frameworks = 'Foundation', 'Security', 'UIKit', 'UserNotifications'
    # Floors, not pins: the generated client needs Connect 1.2.3 and
    # SwiftProtobuf 1.31 (SwiftProtobuf._NameMap(bytecode:)). Connect-Swift
    # 1.2.3 itself pins SwiftProtobuf ~> 1.31.0.
    core.dependency 'Connect-Swift', '>= 1.2.3', '< 2.0'
    core.dependency 'SwiftProtobuf', '>= 1.31.0', '< 2.0'
  end

  # SNSNotificationService and the extension's steps (media, buttons,
  # badge, receipts, communication notifications).
  s.subspec 'NotificationService' do |ext|
    ext.source_files = 'Sources/SNS/Extension/*.swift'
    ext.frameworks = 'UserNotifications', 'Intents'
    ext.dependency 'SNS/Core'
  end
end
