# sns-swift

> **SNS here is [sns.appleby.cloud](https://sns.appleby.cloud), appleby.cloud's push notification service. It is not AWS SNS.**

The iOS SDK for SNS. It registers the app's install, keeps SNS current on
the device (model, OS, app version, locale, timezone, notification
permission and settings), records sessions, and hands SNS the APNs token,
so SNS can target and send to the app's users.

- iOS 16+ (the package also builds on macOS 13+, where its core is tested).
- Swift Package Manager. MIT licensed.

## Install

In Xcode, File → Add Package Dependencies… → `https://github.com/aidenappl/sns-swift`,
or in `Package.swift`:

```swift
.package(url: "https://github.com/aidenappl/sns-swift.git", from: "0.1.0"),
// …
.target(name: "MyApp", dependencies: [.product(name: "SNS", package: "sns-swift")]),
```

In the app target's Signing & Capabilities, add **Push Notifications**. If
you will add a notification service extension (rich media, badges,
delivery receipts), also add an **App Group** and **Keychain Sharing** to
both the app and the extension now, so the install's state is shared from
the first launch.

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
nothing more is sent until the app ships with the right one.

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

The package ships a privacy manifest (`PrivacyInfo.xcprivacy`): no
tracking; it collects a user id (after `identify`), device ids (the install
id, the APNs token, and the IDFV, which SNS stores only as a salted hash)
and product interaction (sessions), for app functionality and analytics.
Reflect those in your App Store privacy answers.

## Develop

```sh
swift test                                                       # the core, on macOS
xcodebuild -scheme SNS -destination 'generic/platform=iOS' build # the iOS build
```

The device API client in `Sources/SNSProto` is generated from
[sns-proto](https://github.com/aidenappl/sns-proto) with `buf generate`
(see `buf.gen.yaml`); never edit it by hand. See [AGENTS.md](AGENTS.md).
