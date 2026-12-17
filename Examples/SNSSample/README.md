# SNS Sample

> **SNS here is sns.appleby.cloud, appleby.cloud's push notification service. It is not AWS SNS.**

A minimal app and notification service extension using this package from
the repo (`../..`). It shows the whole integration:

- `SNSSample/SNSSampleApp.swift`: `SNS.configure` with the App Group,
  `SNS.notificationDelegate`, and the APNs token.
- `SNSSample/ContentView.swift`: permission (and provisional), opt-in, an
  outcome, the badge, and a notification listener.
- `NotificationService/NotificationService.swift`: the extension,
  `SNSNotificationService` with the App Group.
- `Config/`: the Info.plist keys (`SNSAppID`, `NSUserActivityTypes`) and the
  entitlements (Push Notifications, the App Group
  `group.cloud.appleby.sns.sample`, Communication Notifications).

## Build

```sh
xcodebuild -project Examples/SNSSample/SNSSample.xcodeproj -scheme SNSSample \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

## Run on a device

1. Open `SNSSample.xcodeproj`. For both targets, pick your team and change
   the bundle ids (`cloud.appleby.sns.sample` and
   `….NotificationService`) and the App Group to ones your team owns,
   matching `SampleConfig.appGroup`, `AppDelegate.appGroup` and the
   entitlements.
2. Set `SNSAppID` in `Config/App-Info.plist` to your SNS app's id, and add
   your APNs key to that app in SNS (sandbox for a development build).
3. Run on a device (push doesn't reach the simulator from APNs), allow
   notifications, then send a message from the SNS dashboard with an image,
   buttons or a badge increment to see the extension at work.
