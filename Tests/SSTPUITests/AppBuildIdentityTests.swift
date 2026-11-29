import XCTest
@testable import SSTPApp

final class AppBuildIdentityTests: XCTestCase {
    func testPrivateTitleIncludesTestRevisionAndActualBundleVersions() {
        let identity = AppBuildIdentity(info: [
            "CFBundleShortVersionString": "0.15.0",
            "CFBundleVersion": "29", "SSTPTestLabel": "v7"
        ])
        XCTAssertEqual(identity.windowTitle, "SSTP Client — v7・0.15.0（ビルド29）")
        XCTAssertEqual(identity.settingsTitle, "設定 — \(identity.windowTitle)")
    }

    func testReleaseTitleDoesNotClaimAPrivateTestRevision() {
        let identity = AppBuildIdentity(info: [
            "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "42"
        ])
        XCTAssertEqual(identity.windowTitle, "SSTP Client — 1.2.3（ビルド42）")
        XCTAssertNil(identity.testLabel)
    }

    func testMissingOrMalformedValuesDoNotInventABuild() {
        for info: [String: Any] in [[:], ["CFBundleShortVersionString": 15,
                                        "CFBundleVersion": 29, "SSTPTestLabel": true]] {
            let identity = AppBuildIdentity(info: info)
            XCTAssertEqual(identity.windowTitle, "SSTP Client — バージョン不明（ビルド不明）")
            XCTAssertNil(identity.testLabel)
        }
    }

    func testWhitespaceIsTrimmedAndEmptyLabelIsOmitted() {
        let identity = AppBuildIdentity(info: [
            "CFBundleShortVersionString": " 0.15.0\n",
            "CFBundleVersion": "29 ", "SSTPTestLabel": " \n"
        ])
        XCTAssertEqual(identity.windowTitle, "SSTP Client — 0.15.0（ビルド29）")
    }

    func testBundleMetadataChangesAreNotHardcodedToV7() {
        let identity = AppBuildIdentity(info: [
            "CFBundleShortVersionString": "2.0", "CFBundleVersion": "100",
            "SSTPTestLabel": "vNext"
        ])
        XCTAssertEqual(identity.windowTitle, "SSTP Client — vNext・2.0（ビルド100）")
    }

    func testBothWindowScenesAndViewsUseTheSharedIdentity() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func source(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("Sources/SSTPApp/\(name).swift"),
                       encoding: .utf8)
        }
        let scenes = try source("SSTPClientApp")
        XCTAssertTrue(scenes.contains("WindowGroup(Text(AppBuildIdentity.current.windowTitle)"))
        XCTAssertTrue(scenes.contains("WindowGroup(Text(AppBuildIdentity.current.settingsTitle)"))
        XCTAssertTrue(try source("MainWindowView").contains(".navigationTitle(AppBuildIdentity.current.windowTitle)"))
        XCTAssertTrue(try source("SettingsView").contains(".navigationTitle(AppBuildIdentity.current.settingsTitle)"))
    }
}
