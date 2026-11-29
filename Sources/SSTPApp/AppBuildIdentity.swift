import Foundation

/// Identifies the running host app, not the extension selected by macOS.
/// Test labels are injected into development bundles; release builds use the
/// real version/build without assuming a particular private test revision.
struct AppBuildIdentity: Equatable, Sendable {
    let version: String
    let build: String
    let testLabel: String?

    static var current: Self {
        Self(info: Bundle.main.infoDictionary ?? [:])
    }

    init(info: [String: Any]) {
        version = Self.nonEmptyString(info["CFBundleShortVersionString"]) ?? "バージョン不明"
        build = Self.nonEmptyString(info["CFBundleVersion"]) ?? "不明"
        testLabel = Self.nonEmptyString(info["SSTPTestLabel"])
    }

    var windowTitle: String {
        let label = testLabel.map { "\($0)・" } ?? ""
        return "SSTP Client — \(label)\(version)（ビルド\(build)）"
    }

    var settingsTitle: String { "設定 — \(windowTitle)" }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
