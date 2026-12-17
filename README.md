# sns-swift

> **SNS here is [sns.appleby.cloud](https://sns.appleby.cloud), appleby.cloud's push notification service. It is not AWS SNS.**

The iOS SDK for SNS. It registers the app's install, keeps SNS current on
the device (model, OS, app version, locale, timezone, notification
permission and settings), records sessions, and hands SNS the APNs token,
so SNS can target and send to the app's users.

- iOS 15+ (the package also builds on macOS 13+, where its core is tested).
- Swift Package Manager or CocoaPods (for React Native apps). MIT licensed.

## Install

In Xcode, File → Add Package Dependencies… → `https://github.com/aidenappl/sns-swift`,
or in `Package.swift`:

```swift
.package(url: "https://github.com/aidenappl/sns-swift.git", from: "0.1.0"),
// …
.target(name: "MyApp", dependencies: [.product(name: "SNS", package: "sns-swift")]),
```

Or with CocoaPods: see [CocoaPods](#cocoapods).

In the app target's Signing & Capabilities, add **Push Notifications**. If
you will add the notification service extension (rich media, buttons,
badges, delivery receipts), also add one **App Group** to both the app and
the extension now, so the badge counter and the event queue are shared
from the first launch. See [Notification service extension](#notification-service-extension).

### CocoaPods

For apps that build with CocoaPods, such as bare React Native apps
(`use_frameworks!`, static or dynamic). `SNS.podspec` is not on CocoaPods
trunk; take it from this repo at a release tag. Add it to the app target and,
if you have one, the notification service extension target:

```ruby
sns = { :git => 'https://github.com/aidenappl/sns-swift.git', :tag => 'v0.1.0' }
# Connect-Swift's last CocoaPods trunk release (1.2.1) is older than SNS
# needs; take 1.2.3 from its repo. SwiftProtobuf comes from trunk.
connect = { :git => 'https://github.com/connectrpc/connect-swift.git', :tag => '1.2.3' }

target 'MyApp' do
  pod 'SNS', sns
  pod 'Connect-Swift', connect
end

target 'MyAppNotificationService' do
  pod 'SNS', sns
  pod 'Connect-Swift', connect
end
```

- Use `pod 'SNS'` (the whole SDK) in both targets: CocoaPods then builds
  SNS once, extension-safe, for both. An app with no extension may use
  `pod 'SNS/Core'`; `SNS/NotificationService` is `SNSNotificationService`.
- Xcode 27 refuses to build pods whose deployment target is below iOS 15,
  which Connect-Swift (12) and SwiftProtobuf (11) declare. Raise them in
  `post_install` (React Native apps often already do):

```ruby
post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      if config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'].to_f < 15.1
        config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.1'
      end
    end
  end
end
```

Then `pod install`, and `import SNS` as with SwiftPM. Everything below
applies unchanged; for the extension, step 1 of [Add it](#add-it) is the
`pod` line instead of Frameworks and Libraries.

## Set up

```swift
import SNS
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        SNS.configure(appId: "<your SNS app id>", options: SNSOptions(
            appGroup: "group.com.example.app",                    // optional
            keychainAccessGroup: "ABCDE12345.com.example.app.shared" // optional
        ))
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        SNS.didRegisterForRemoteNotifications(deviceToken: deviceToken)
    }
}
```

With SwiftUI, attach the delegate with `@UIApplicationDelegateAdaptor(AppDelegate.self)`.

`configure` defaults to `https://sns-api.appleby.cloud`; pass `baseURL:` to
use another SNS. From then on the SDK, by itself:

- creates the install on first launch and keeps its id and `sni_` install
  token in the Keychain;
- reports the device and the notification permission at launch, and again
  in the foreground when anything changed;
- records a session for each stay in the foreground and reports it when
  the app goes to the background (a failed report is retried later; SNS
  keeps sessions up to 7 days old);
- re-registers for push at every launch when permitted, and sends SNS the
  token only when it, its APNs environment or the opt-in changed.

## Use

```swift
// Ask for permission (registers for push when granted).
try await SNS.requestPermission()
// Or quietly: notifications go to the notification center, no prompt.
try await SNS.requestPermission(provisional: true)

// After sign-in: link the install to your user. The identity token is a
// short-lived ES256 JWT your backend signs for the user (go-sns's
// IdentityToken); its `sub` is your user id.
try await SNS.identify(identityToken: tokenFromYourBackend)

// At sign-out. The device stays registered for push.
try await SNS.logout()

// Your in-app notifications switch, separate from the OS permission.
try await SNS.optOut()
try await SNS.optIn()

// Clear the app icon's badge and SNS's badge counter.
try await SNS.resetBadge()
```

Calls before `SNS.configure` throw `SDKError.misuse`. Network failures
throw `SDKError.unavailable`; the SDK retries state reports on its own.
An app id SNS doesn't know is logged once as a configuration error, and
nothing more is sent until the app ships with the right one. A refused
call throws `SDKError.unauthenticated(message, reason:)`; `reason` is SNS's
stable code (`RefusalReason`, such as `.identityTokenRefused`) when SNS
sends one, so branch on it rather than on the message.

## Notification interactions

Install SNS's notification delegate in `didFinishLaunching`, right after
`SNS.configure` (before it returns, so a launch from a notification is
seen). Nothing is swizzled:

```swift
SNS.configure(appId: "<your SNS app id>")
UNUserNotificationCenter.current().delegate = SNS.notificationDelegate
SNS.notificationDelegate.forwardTo = self // optional: your own delegate
```

It records, for SNS notifications, each one shown in the foreground,
opened, acted on (which button), replied to and dismissed, then forwards
the call to `forwardTo`. Without a `forwardTo` that decides, foreground
notifications show as `foregroundPresentation` (banner, list, sound,
badge). Dismissals are only reported for categories with
`.customDismissAction`.

Keeping your own delegate instead? Call the helpers from it:

```swift
func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                            withCompletionHandler completionHandler: @escaping () -> Void) {
    SNS.handle(response)
    // … your handling
    completionHandler()
}

func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    SNS.handle(willPresent: notification)
    completionHandler([.banner, .list, .sound])
}
```

Listen for them in the app, for deep links and the like:

```swift
SNS.addNotificationListener { event in
    switch event.kind {
    case .opened: openDeepLink(event.userInfo["deep_link"])
    case .action(let id): handleButton(id)
    case .textReply(let id, let text): send(text, from: id)
    case .dismissed, .presentedForeground: break
    }
}
```

A text reply's text reaches your listener only: SNS records that there was
a reply, never what it said.

## Outcomes

Record the conversions you care about; SNS attributes them to the
notifications that led to them:

```swift
try await SNS.trackOutcome(name: "expense_confirmed", value: 42.5)
// Directly from one message (its id is the payload's sns.m):
try await SNS.trackOutcome(name: "opened_receipt", messageId: messageId)
```

`name` is 1-128 characters and `value` a finite number.

## Delivery of events

Interactions and outcomes are written to disk first (the App Group's
container when `SNSOptions.appGroup` is set, so the notification service
extension can add to it) and sent in batches: a moment after each event,
in the foreground and in the background. A failed batch is retried with
backoff (5 seconds, doubling to 30 minutes); retries are safe because SNS
dedupes events by id. Events SNS refuses are dropped, as are events older
than 7 days (SNS wouldn't take them) and the oldest beyond 1,000 queued.
`SNS.flush()` sends now.

## Notification service extension

`SNSNotificationService` does the work a notification needs before it
shows. For each SNS notification (one with an `sns` block; others pass
through untouched):

| Step | What it does |
| --- | --- |
| Receipt | Queues `received` in the App Group; the app sends it with its other events. The extension makes no SNS call. |
| Badge | Adds `sns.badge_inc` to the App Group's badge counter and shows the sum (never below 0). A badge SNS set outright (`aps.badge`) shows as sent and becomes the counter. `SNS.resetBadge()` sets it back to 0. |
| Buttons | Registers the message's buttons (up to 3) as a category. Every SNS category, including the plain one given to messages without buttons, reports dismissals (`.customDismissAction`). |
| Media | Attaches `sns.media` within Apple's limits (image or GIF 10 MB, audio 5 MB, video 50 MB) and the time left; a download over the limit is stopped, not finished. Anything that fails leaves the text. |
| Sender | Makes a communication notification (the sender's name and avatar) from `sns.sender`, or from `sender(for:payload:)`. |

It works within 25 seconds (`timeBudget`); if the system's time runs out
first, the most complete content so far is shown. Downloaded media waits
in the extension's temporary directory as `sns-media-*` files; each run
first deletes the ones older than 10 minutes. The interruption level,
relevance score, thread id and summary argument SNS sent are kept.

### Add it

1. File → New → Target → **Notification Service Extension**. In the new
   target's General tab, add the `SNS` library under Frameworks and
   Libraries (with CocoaPods, add `pod 'SNS'` to the extension's target
   instead: [CocoaPods](#cocoapods)).
2. Give the app and the extension the same **App Group**
   (`group.com.example.app`) and pass it to `SNS.configure`:
   `SNSOptions(appGroup: "group.com.example.app")`. Without it there are no
   receipts and no badge increments: the app can't read the extension's
   container.
3. Replace the generated `NotificationService.swift`:

```swift
import SNS

final class NotificationService: SNSNotificationService {
    override var appGroup: String? { "group.com.example.app" }
}
```

The extension runs only for notifications with `mutable-content`. SNS
sets it on messages with media, buttons or a badge increment.

### Your own categories

`setNotificationCategories` replaces every category, including the ones the
extension registered for buttons. Register yours with
`await SNS.setAppCategories(categories)` instead, which keeps SNS's. A
message that names one of your categories (`category`) and has no buttons
keeps it. SNS keeps its 32 most recently used categories.

### Communication notifications

A message with a sender shows as a message from a person, with their name
and avatar. Turn it on in the **app** target:

- Signing & Capabilities → **Communication Notifications**.
- Info.plist: `NSUserActivityTypes` = [`INSendMessageIntent`].

SNS sends the sender as `sns.sender`:

```json
{"sns": {"sender": {"id": "u_42", "display_name": "Ada", "avatar_url": "https://example.com/ada.png"}}}
```

Until your messages carry it, build one from your own data:

```swift
final class NotificationService: SNSNotificationService {
    override var appGroup: String? { "group.com.example.app" }

    override func sender(for request: UNNotificationRequest, payload: SNSPayload) -> SNSPayload.Sender? {
        guard let sns = request.content.userInfo["sns"] as? [String: Any],
              let data = sns["data"] as? [String: Any],
              let id = data["from_id"] as? String, let name = data["from_name"] as? String else {
            return nil
        }
        return SNSPayload.Sender(id: id, displayName: name)
    }
}
```

Avatars are https only, at most 1 MB, fetched within the time budget.

## The install id

SNS knows each app-on-a-device by an install id, a UUID the SDK makes on
first launch. It lives in the Keychain, so it survives deleting and
reinstalling the app: SNS records a reinstall instead of a new device. If
SNS refuses it (the install was deleted, or the Keychain kept the id but
lost its token), the SDK starts a new install id and sends everything
again, at most once per launch. Before the device's first unlock after a
restart the Keychain can't be read; the SDK then waits for the next
foreground rather than start a new install. `SNS.installId` reads it,
for support tooling.

## Privacy

The SDK never logs an install id, a token, the IDFV or a user id; its log
lines (unified log, subsystem `cloud.appleby.sns`, or
`SNSOptions.logHandler`) carry only what happened and SNS's explanation.

The package ships a privacy manifest (`PrivacyInfo.xcprivacy`). In App
Store Connect → App Privacy, answer for the SDK:

| Data type | Collected | Linked to the user | Used for tracking | Purposes |
| --- | --- | --- | --- | --- |
| Identifiers → **User ID** (only if you call `identify`) | Yes | Yes | No | App Functionality, Analytics |
| Identifiers → **Device ID** (the install id, the APNs token, the IDFV, which SNS stores only as a salted hash) | Yes | Yes | No | App Functionality, Analytics |
| Usage Data → **Product Interaction** (sessions; notifications received, shown, opened, acted on, dismissed; outcomes) | Yes | Yes | No | App Functionality, Analytics |

The SDK collects nothing else: no contact info, location, contacts or
message contents. A text reply's text stays on the device. The sender
names and media a notification shows come from your own messages. The
manifest also declares the SDK's `UserDefaults` use (reasons `CA92.1`, its
own state, and `1C8F.1`, the App Group shared with the extension).

## Develop

```sh
swift test                                                       # the core, on macOS
xcodebuild -scheme SNS -destination 'generic/platform=iOS' build # the iOS build
scripts/pod-lint.sh                                              # SNS.podspec (CocoaPods)
```

[`Examples/SNSSample`](Examples/SNSSample) is a minimal app and notification
service extension using the package; see its README to build or run it.

The device API client in `Sources/SNSProto` is generated from
[sns-proto](https://github.com/aidenappl/sns-proto) with `buf generate`
(see `buf.gen.yaml`); never edit it by hand. See [AGENTS.md](AGENTS.md).
