// SDKLocation.swift — macOS アプリの pin テストが SDK（sstp-sdk）のソースを読むための場所。
//
// ★ 探す順: 環境変数 SSTP_SDK_ROOT → このリポジトリの隣の ../sstp-sdk（Package.swift の path 依存と同じ）
//   → SwiftPM の checkout（.build/checkouts/sstp-sdk。URL 依存へ切り替えた後）。
//   見つからなければテストを**失敗**させる（スキップにすると pin が空振りで緑になる）。

import Foundation
import XCTest

public enum SDKLocation {

    /// このリポジトリ（sstp-sdk-based-mac-client）のルート。
    public static let appRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // MacTestSupport
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repository root

    public static var candidates: [URL] {
        var out: [URL] = []
        if let env = ProcessInfo.processInfo.environment["SSTP_SDK_ROOT"], !env.isEmpty {
            out.append(URL(fileURLWithPath: env))
        }
        out.append(appRoot.deletingLastPathComponent().appendingPathComponent("sstp-sdk"))
        out.append(appRoot.appendingPathComponent(".build/checkouts/sstp-sdk"))
        return out
    }

    private static func looksLikeTheSDK(_ url: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: url.appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift").path)
    }

    /// SDK のルート。`Sources/SSTPTunnel/PacketTunnelProvider.swift` がある最初の候補。
    /// ★ SSTP_SDK_ROOT を指定したのに SDK でなければ**失敗**する（黙って隣のリポジトリへ落ちると、
    ///   ビルドしたのとは別の木を走査したまま緑になる）。
    public static func root(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        if let env = ProcessInfo.processInfo.environment["SSTP_SDK_ROOT"], !env.isEmpty {
            let url = URL(fileURLWithPath: env)
            guard looksLikeTheSDK(url) else {
                XCTFail("SSTP_SDK_ROOT=\(env) は SDK（sstp-sdk）のルートではない", file: file, line: line)
                throw CocoaError(.fileNoSuchFile)
            }
            return url
        }
        for c in candidates where looksLikeTheSDK(c) {
            return c
        }
        XCTFail("SDK（sstp-sdk）のソースが見つからない: \(candidates.map(\.path))。SSTP_SDK_ROOT で指定できる",
                file: file, line: line)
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
