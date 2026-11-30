// TunnelControllerProviderConfigurationTests.swift — macOS アプリが NE に保存する
// providerConfiguration の golden。
//
// ★ 分離前の `TunnelController` は辞書を手書きしていた。SDK の `SSTPProviderConfiguration`
//   に寄せた後も、拡張が読む値が変わっていないことを**実際の辞書**で固定する
//   （ソースの grep だけでは、引数の取り違えや値の変化を捕まえられない）。
// ★ 意図した差分は 1 つだけ: SNI の前後の空白を除く（以前は `--sni " x "` がそのまま TLS に渡った）。
//   保存済みのプロファイルは `ConnectionProfile.make` / `revalidated()` で既に trim 済み。

import Foundation
import XCTest
@testable import SSTPApp
import SSTPCore

final class TunnelControllerProviderConfigurationTests: XCTestCase {

    private func endpoint(sni: String, profileID: UUID?) -> TunnelController.Endpoint {
        TunnelController.Endpoint(host: "vpn.invalid", port: 8443, sni: sni, username: "synthetic-user",
                                  auth: .msChapV2, routes: RoutePlan.Mode.vpnSubnet.rawValue,
                                  profileID: profileID)
    }

    /// 分離前の手書き辞書と同じキーと値（型も含めて NSDictionary で比べる）。
    func testTheDictionaryMatchesThePreSplitLiteral() {
        let id = UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!
        let conf = TunnelController.providerConfiguration(for: endpoint(sni: "", profileID: id),
                                                          lane: .rootFile)
        let expected: [String: Any] = [
            "host": "vpn.invalid",
            "port": NSNumber(value: 8443),
            "sni": "vpn.invalid",                // 空なら host
            "auth": "mschapv2",
            "routes": RoutePlan.Mode.vpnSubnet.rawValue,
            CredentialStrategy.configurationKey: CredentialStrategy.rootFile.rawValue,
            "profileID": "3F2504E0-4F89-41D3-9A0C-0305E82C3301",
        ]
        XCTAssertEqual(conf as NSDictionary, expected as NSDictionary)
        // macOS アプリは provider 側の自動再接続を有効にしない（キー自体を書かない）。
        XCTAssertNil(conf[TunnelReconnectPlanner.configurationKey])
    }

    func testProfileIDIsOmittedWhenAbsentAndTheLaneIsCarried() {
        let conf = TunnelController.providerConfiguration(for: endpoint(sni: "sni.invalid", profileID: nil),
                                                          lane: .keychainReference)
        XCTAssertNil(conf["profileID"])
        XCTAssertEqual(conf["sni"] as? String, "sni.invalid")
        XCTAssertEqual(conf[CredentialStrategy.configurationKey] as? String,
                       CredentialStrategy.keychainReference.rawValue)
        XCTAssertEqual(Set(conf.keys), ["host", "port", "sni", "auth", "routes",
                                        CredentialStrategy.configurationKey])
    }

    /// 意図した差分: SNI の前後の空白は除く。空白だけなら host に落ちる。
    func testSNIWhitespaceIsTrimmed() {
        XCTAssertEqual(TunnelController.providerConfiguration(for: endpoint(sni: " sni.invalid\n", profileID: nil),
                                                              lane: .rootFile)["sni"] as? String, "sni.invalid")
        XCTAssertEqual(TunnelController.providerConfiguration(for: endpoint(sni: "   ", profileID: nil),
                                                              lane: .rootFile)["sni"] as? String, "vpn.invalid")
    }
}
