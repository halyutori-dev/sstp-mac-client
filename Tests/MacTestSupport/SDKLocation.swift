// SDKLocation.swift — macOS アプリの pin テストが SDK（sstp-sdk）のソースを読むための場所。
//
// ★ 探す順: 環境変数 SSTP_SDK_ROOT → SwiftPM の checkout（ビルドに使われた木。
//   Package.resolved の revision と一致するものだけ）。隣の ../sstp-sdk は見ない（別の版でありうる）。
//   見つからなければテストを**失敗**させる（スキップにすると pin が空振りで緑になる）。

import Foundation
import XCTest

public enum SDKLocation {

    /// Package.swift の SDK の参照（SDKDependencyPinTests が manifest と一致を確かめる）。
    public static let sdkURL = "git@gitlab-local:ratran/sstp-sdk.git"
    public static let sdkVersion = "0.1.0"

    /// このリポジトリ（sstp-sdk-based-mac-client）のルート。
    public static let appRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // MacTestSupport
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repository root

    /// SwiftPM の checkout の候補（既定の .build と、test.sh の TEST_SCRATCH_PATH）。
    public static var candidates: [URL] {
        var out: [URL] = []
        if let scratch = ProcessInfo.processInfo.environment["TEST_SCRATCH_PATH"], !scratch.isEmpty {
            out.append(URL(fileURLWithPath: scratch).appendingPathComponent("checkouts/sstp-sdk"))
        }
        out.append(appRoot.appendingPathComponent(".build/checkouts/sstp-sdk"))
        return out
    }

    private static func looksLikeTheSDK(_ url: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: url.appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift").path)
    }

    public struct ResolvedPin: Equatable {
        public let location: String
        public let version: String?
        public let revision: String
    }

    /// Package.resolved の sstp-sdk の行。無ければ throw（解決されていない＝走査対象が決まらない）。
    public static func resolvedPin() throws -> ResolvedPin {
        let data = try Data(contentsOf: appRoot.appendingPathComponent("Package.resolved"))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pins = json["pins"] as? [[String: Any]],
              let pin = pins.first(where: { ($0["identity"] as? String) == "sstp-sdk" }),
              let location = pin["location"] as? String,
              let state = pin["state"] as? [String: Any],
              let revision = state["revision"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return ResolvedPin(location: location, version: state["version"] as? String, revision: revision)
    }

    /// SSTP_SDK_ROOT で手元の SDK の木を明示しているか（`swift package edit` の作業中など）。
    public static var isOverridden: Bool {
        !(ProcessInfo.processInfo.environment["SSTP_SDK_ROOT"]?.isEmpty ?? true)
    }

    /// git の作業木の HEAD。
    public static func headRevision(of root: URL) throws -> String {
        try revision(of: "HEAD", in: root)
    }

    /// git の rev（`HEAD`・`refs/tags/<版>^{commit}` など）が指す commit。
    public static func revision(of rev: String, in root: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", root.path, "rev-parse", "--verify", rev]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// SDK のルート。
    /// * SSTP_SDK_ROOT があればそれ（SDK でなければ**失敗**。ほかの候補へは落ちない）。
    /// * 無ければ SwiftPM の checkout のうち、**Package.resolved の revision と一致する**もの。
    ///   一致するものが無ければ失敗する（古い clone や別の版を読んで緑にしない）。
    public static func root(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        if let env = ProcessInfo.processInfo.environment["SSTP_SDK_ROOT"], !env.isEmpty {
            let url = URL(fileURLWithPath: env)
            guard looksLikeTheSDK(url) else {
                XCTFail("SSTP_SDK_ROOT=\(env) は SDK（sstp-sdk）のルートではない", file: file, line: line)
                throw CocoaError(.fileNoSuchFile)
            }
            return url
        }
        let pinned = try resolvedPin().revision
        var seen: [String] = []
        for c in candidates where looksLikeTheSDK(c) {
            let head = (try? headRevision(of: c)) ?? "?"
            if head == pinned { return c }
            seen.append("\(c.path)@\(head.prefix(12))")
        }
        XCTFail("Package.resolved の revision \(pinned.prefix(12)) の SDK の checkout が無い（見つけたもの: \(seen)）。"
                + "swift package resolve を実行するか、SSTP_SDK_ROOT で指定する", file: file, line: line)
        throw CocoaError(.fileNoSuchFile)
    }

    /// SDK のモジュール（SSTPCore / SSTPKeychain / SSTPKit / SSTPTunnel）と Samples はそちらのルート、
    /// それ以外（アプリ・入口・ツール・Resources・scripts・Tests）はこのリポジトリのルートで解決する。
    public static func url(_ relativePath: String) throws -> URL {
        let sdkPrefixes = ["Sources/SSTPCore", "Sources/SSTPKeychain", "Sources/SSTPKit",
                           "Sources/SSTPTunnel/", "Samples/"]
        if relativePath == "Sources/SSTPTunnel" || sdkPrefixes.contains(where: { relativePath.hasPrefix($0) }) {
            return try root().appendingPathComponent(relativePath)
        }
        return appRoot.appendingPathComponent(relativePath)
    }
}

/// アプリと SDK の `Sources/` をまとめて走査した結果。`relativePath` は SDK 側に `sdk:` を前置する。
public struct CombinedSourceScan {
    public let files: [ScannedFile]

    public init() throws {
        let app = try SourceScan(root: SDKLocation.appRoot.appendingPathComponent("Sources"))
        let sdk = try SourceScan(root: try SDKLocation.root().appendingPathComponent("Sources"))
        // 片側だけで床を満たさないように、それぞれに下限を置く（分離時点: アプリ 49 / SDK 61）。
        XCTAssertGreaterThanOrEqual(app.files.count, 30, "アプリの Sources を走査できていない")
        XCTAssertGreaterThanOrEqual(sdk.files.count, 40, "SDK の Sources を走査できていない")
        files = app.files + sdk.files.map { ScannedFile(relativePath: "sdk:" + $0.relativePath, lines: $0.lines) }
    }
}
