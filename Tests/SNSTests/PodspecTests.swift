import Foundation
@testable import SNS
import XCTest

/// SNS.podspec (CocoaPods, for React Native apps) ships the same sources as
/// Package.swift. These pin what would otherwise drift silently between the
/// two.
final class PodspecTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SNSTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent()
    }

    private func podspec() throws -> String {
        try String(contentsOf: root.appendingPathComponent("SNS.podspec"), encoding: .utf8)
    }

    /// A release tag serves both package managers, so the podspec's version
    /// is the SDK's (the version SNS sees in DeviceInfo.sdk_version).
    func testPodspecVersionIsTheSDKVersion() throws {
        let line = try XCTUnwrap(
            podspec().split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("s.version ") },
            "SNS.podspec has no s.version line"
        )
        XCTAssertTrue(line.contains("'\(SNS.sdkVersion)'"), "SNS.podspec \(line) != SNS.sdkVersion \(SNS.sdkVersion)")
    }

    /// CocoaPods compiles every subspec into one module, so the podspec's
    /// globs must cover each Swift file of the SNS and SNSProto targets
    /// (and only those directories).
    func testPodspecCoversEverySourceDirectory() throws {
        let spec = try podspec()
        let fm = FileManager.default
        let sources = root.appendingPathComponent("Sources")
        let enumerator = try XCTUnwrap(fm.enumerator(at: sources, includingPropertiesForKeys: nil))
        var dirs = Set<String>()
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let dir = url.deletingLastPathComponent().path.replacingOccurrences(of: root.path + "/", with: "")
            dirs.insert(dir)
        }
        XCTAssertEqual(dirs, ["Sources/SNS", "Sources/SNS/Extension", "Sources/SNSProto"],
                       "a new source directory needs a glob in SNS.podspec")
        for dir in dirs {
            XCTAssertTrue(spec.contains("'\(dir)/*.swift'"), "SNS.podspec has no glob for \(dir)")
        }
    }
}
