// MacIdentityPinTests.swift — macOS アプリの識別子（以前は SDK に埋め込まれていた）の golden と、
// 3 つの写し（Swift の定数・拡張の Info.plist・保存済みの資格情報が使う値）の一致。
//
// ★ なぜ golden（字面そのもの）を置くか:
//   keychain の service / access group と root 専用ファイルの候補パスは、**既に保存されている
//   資格情報を見つけるための値**である。定数と plist を互いに比べるだけだと、両方が一緒に
//   ずれたとき（改名など）に緑のまま、既存の利用者のパスワードが「無い」ことになる。
//   値を変えるなら移行を設計してからこの golden を変える。
// ★ SDK はこれらの値を持たない（`SDKPackageShapeTests.testSDKSourcesCarryNoProductIdentifiers`）。
//   拡張は自分の Info.plist から読み、アプリと sstpcred は SSTPMacIdentity の定数を使う。

import Foundation
import XCTest
import MacTestSupport
import SSTPCore
import SSTPKeychain
import SSTPMacIdentity

final class MacIdentityPinTests: XCTestCase {

    private static func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: SDKLocation.appRoot.appendingPathComponent(path))
        return try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                             "\(path) が辞書ではない")
    }

    private static let sysexPlist = "Resources/SSTPTunnel/Info.plist"
    private static let appexPlist = "Resources/SSTPTunnelAppex/Info.plist"

    // MARK: - golden（分離前に SDK が持っていた字面）

    func testTheIdentifiersAreByteIdenticalToTheShippedValues() {
        XCTAssertEqual(TunnelBundle.identifier, "com.ratrun.sstpclient.tunnel")
        XCTAssertEqual(AppGroup.identifier, "2U5G544JTD.com.ratrun.sstpclient")
        XCTAssertEqual(KeychainCredentialStore.service, "com.ratrun.sstpclient.vpn")
        XCTAssertEqual(KeychainScope.production.accessGroup, "2U5G544JTD.com.ratrun.sstpclient")
        XCTAssertEqual(KeychainScope.production.service, "com.ratrun.sstpclient.vpn")
        // 順序も値の一部（拡張は最初に検証を通った候補を使う）。
        XCTAssertEqual(CredentialFilePaths.candidateDirectories, [
            "/var/root/Library/Group Containers/2U5G544JTD.com.ratrun.sstpclient",
            "/Library/Application Support/com.ratrun.sstpclient",
            "/var/db/com.ratrun.sstpclient",
        ])
        XCTAssertEqual(CredentialFilePaths.probePaths,
                       CredentialFilePaths.candidateDirectories.map { "\($0)/\(CredentialFilePaths.probeFileName)" })
        // NSError の domain とログの subsystem は拡張の bundle ID から作られる（従来と同じ字面）。
        XCTAssertEqual(ProviderFailureDomain.name(providerBundleIdentifier: TunnelBundle.identifier),
                       "com.ratrun.sstpclient.tunnel")
    }

    // MARK: - 拡張の Info.plist ⇔ 定数

    /// 2 つの包み方とも bundle ID が定数と同じ（domain / subsystem はここから決まる）。
    func testBothExtensionPlistsCarryTheTunnelBundleIdentifier() throws {
        for path in [Self.sysexPlist, Self.appexPlist] {
            XCTAssertEqual(try Self.plist(path)["CFBundleIdentifier"] as? String, TunnelBundle.identifier, path)
        }
    }

    /// sysex（root-file lane）の候補ディレクトリ = sstpcred が書く場所（順序も同じ）。
    /// SDK の検証（fail-closed の parser）を通ることも確かめる。
    func testTheSysexPlistCarriesTheRootCredentialDirectoriesSstpcredWrites() throws {
        let info = try Self.plist(Self.sysexPlist)
        XCTAssertEqual(info[CredentialFilePaths.infoDirectoriesKey] as? [String], CredentialFilePaths.candidateDirectories)
        XCTAssertEqual(CredentialFilePaths.directories(infoDictionary: info), CredentialFilePaths.candidateDirectories,
                       "SDK の検証を通らない（拡張は root-file lane で接続しない）")
    }

    /// appex（keychain-reference lane）の scope = アプリが保存に使う scope。
    func testTheAppexPlistCarriesTheProductionKeychainScope() throws {
        let info = try Self.plist(Self.appexPlist)
        let scope = try XCTUnwrap(KeychainScope.forProvider(infoDictionary: info),
                                  "appex の Info.plist から scope を作れない（拡張は keychain lane で接続しない）")
        XCTAssertEqual(scope.accessGroup, KeychainScope.production.accessGroup)
        XCTAssertEqual(scope.service, KeychainScope.production.service)
    }

    /// sysex は keychain lane を使わない（root では利用者のキーチェーンに届かない）ので scope を持たない。
    /// appex は root-file を読めない（0600 root 所有）ので候補を持たない。どちらも持てば誤設定を隠す。
    func testEachPackagingCarriesOnlyTheKeysOfItsOwnLane() throws {
        let sysex = try Self.plist(Self.sysexPlist)
        XCTAssertNil(sysex[KeychainScope.infoAccessGroupKey])
        XCTAssertNil(sysex[KeychainScope.infoServiceKey])
        let appex = try Self.plist(Self.appexPlist)
        XCTAssertNil(appex[CredentialFilePaths.infoDirectoriesKey])
    }

    /// `build-app.sh` の preflight（拡張の Info.plist の値を検査する側）も同じ service を期待する。
    func testTheBuildPreflightExpectsTheSameKeychainService() throws {
        let script = try String(contentsOf: SDKLocation.appRoot.appendingPathComponent("scripts/build-app.sh"),
                                encoding: .utf8)
        XCTAssertTrue(script.contains("KEYCHAIN_SERVICE=\"\(KeychainCredentialStore.service)\""),
                      "build-app.sh の KEYCHAIN_SERVICE が定数と違う")
        XCTAssertTrue(script.contains("SSTPRootCredentialDirectories") && script.contains("SSTPKeychainAccessGroup"),
                      "build-app.sh が拡張の Info.plist の資格情報の場所を検査していない")
    }
}
