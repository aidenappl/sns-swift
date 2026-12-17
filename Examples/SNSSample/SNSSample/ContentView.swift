import SNS
import SwiftUI

/// One screen exercising the SDK: permission, opt-in, an outcome, the
/// badge, and the last notification the user touched.
struct ContentView: View {
    let configured: Bool

    @State private var status = ""
    @State private var lastEvent = "None yet"
    @State private var optedIn = true

    var body: some View {
        NavigationStack {
            List {
                if !configured {
                    Section {
                        Text("Set SNSAppID in Config/App-Info.plist to connect to SNS.")
                    }
                }
                Section("Notifications") {
                    Button("Ask for permission") { run { _ = try await SNS.requestPermission() } }
                    Button("Ask quietly (provisional)") { run { _ = try await SNS.requestPermission(provisional: true) } }
                    Toggle("Receive notifications", isOn: $optedIn)
                        .onChange(of: optedIn) { value in
                            run { value ? try await SNS.optIn() : try await SNS.optOut() }
                        }
                    Button("Clear the badge") { run { try await SNS.resetBadge() } }
                }
                Section("Outcomes") {
                    Button("Record a sample outcome") {
                        run { try await SNS.trackOutcome(name: "sample_tapped", value: 1) }
                    }
                }
                Section("Last notification") {
                    Text(lastEvent)
                }
                if !status.isEmpty {
                    Section("Status") {
                        Text(status).font(.footnote)
                    }
                }
            }
            .navigationTitle("SNS Sample")
        }
        .task {
            SNS.addNotificationListener { event in
                lastEvent = Self.describe(event)
            }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await work()
                status = "Done"
            } catch {
                status = "Failed: \(error)"
            }
        }
    }

    private static func describe(_ event: SNSNotificationEvent) -> String {
        let what: String
        switch event.kind {
        case .opened: what = "Opened"
        case .action(let id): what = "Button \(id)"
        case .textReply(let id, _): what = "Reply via \(id)"
        case .dismissed: what = "Dismissed"
        case .presentedForeground: what = "Shown in the foreground"
        }
        return event.url.map { "\(what) → \($0.absoluteString)" } ?? what
    }
}
