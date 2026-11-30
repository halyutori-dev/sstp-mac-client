// AppSDKContractPinTests.swift — macOS アプリが SDK の契約に従っていることの pin（SDK 分離で SDK 側から移した分）。

import Foundation
import XCTest
import MacTestSupport

final class AppSDKContractPinTests: XCTestCase {

    private func appSource(_ rel: String) throws -> String {
        let text = try String(contentsOf: SDKLocation.appRoot.appendingPathComponent(rel), encoding: .utf8)
        XCTAssertFalse(text.isEmpty, "\(rel) を読めていない（pin が空振り）")
        return text
    }

    /// macOS アプリはアプリ側で再接続するので、provider 側の自動再接続のキーを書かない（二重にしない）。
    func testTheMacOSAppNeverEnablesProviderSideReconnect() throws {
        for rel in ["Sources/SSTPApp/TunnelController.swift", "Sources/SSTPApp/VPNTunnelProbe.swift"] {
            let text = try appSource(rel)
            XCTAssertTrue(text.contains("providerConfiguration"), "\(rel) を読めていない（pin が空振り）")
            XCTAssertFalse(text.contains("TunnelReconnectPlanner"), "\(rel) が provider 側の再接続を有効にしうる")
            XCTAssertFalse(text.contains("\"autoReconnect\""), "\(rel) が autoReconnect を providerConfiguration に書いている")
        }
    }

    /// 経路モードの綴り（"vpn-subnet" / "all"）は SDK の RoutePlan.Mode だけが持つ。アプリは rawValue を通す。
    func testRouteModeSpellingsInTheAppGoThroughRoutePlan() throws {
        let scan = try SourceScan(root: SDKLocation.appRoot.appendingPathComponent("Sources"))
        let paths = Set(scan.files.map(\.relativePath))
        for expected in ["SSTPApp/TunnelController.swift", "SSTPApp/UIConnectProbe.swift"] {
            XCTAssertTrue(paths.contains(expected), "走査対象に \(expected) が無い")
        }
        var offenders: [String] = []
        for file in scan.files {
            for (i, line) in file.lines.enumerated() where !SourceScan.isComment(line) {
                for literal in ["\"vpn-subnet\"", "\"all\""] where line.contains(literal) {
                    offenders.append("\(file.relativePath):\(i + 1) \(literal)")
                }
            }
        }
        XCTAssertEqual(offenders, [], "経路モードの文字列リテラルがアプリにある:\n" + offenders.joined(separator: "\n"))
    }

    /// providerConfiguration のキーは SDK の `SSTPProviderConfiguration` が唯一の正。アプリは手書きしない。
    func testTheAppBuildsAndReadsTheProviderConfigurationThroughTheSDK() throws {
        let text = try appSource("Sources/SSTPApp/TunnelController.swift")
        let code = text.split(separator: "\n").filter { !SourceScan.isComment(String($0)) }.joined(separator: "\n")
        XCTAssertTrue(code.contains("SSTPProviderConfiguration.dictionary("), "構成を SDK で組み立てていない")
        XCTAssertTrue(code.contains("SSTPProviderConfiguration.profileID(in:"), "構成の識別子を SDK で読んでいない")
        XCTAssertTrue(code.contains("SSTPProviderConfiguration.routes(in:"), "経路のモードを SDK で読んでいない")
        // macOS アプリはアプリ側で再接続する（provider 側の自動再接続のキーを書かない）。
        XCTAssertEqual(code.components(separatedBy: "autoReconnect:").count - 1, 1,
                       "providerConfiguration を組み立てる箇所が 1 つでない（別の箇所で有効にしうる）")
        XCTAssertTrue(code.contains("autoReconnect: nil"), "provider 側の自動再接続を有効にしうる")
        for literal in ["\"host\":", "\"port\":", "\"sni\":", "\"auth\":", "conf[\"profileID\"]",
                        "conf[\"routes\"]"] {
            XCTAssertFalse(code.contains(literal), "providerConfiguration のキーを手書きしている: \(literal)")
        }
    }
}
