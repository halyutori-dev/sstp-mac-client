// SstpcredMainDelegationPinTests.swift — `sstpcred` は root 専用ファイルの公開・削除を
// SDK の `RootCredentialFileStore` に委ね、自分では書かない・消さない。
//
// ★ store そのものの実行時テスト（原子的な公開、rename 失敗の巻き戻し、並行 install、
//   symlink / world-writable の拒否、ACL の除去）は SDK の SstpcredRootFileWriterTests にある。

#if os(macOS)
import Foundation
import XCTest
import MacTestSupport

final class SstpcredMainDelegationPinTests: XCTestCase {

    func testMainOnlyDelegatesInstallAndRemovalToStore() throws {
        let source = try String(contentsOf: try SDKLocation.url("Sources/sstpcred/main.swift"),
                                encoding: .utf8)
        XCTAssertTrue(source.contains("RootCredentialFileStore().install"))
        XCTAssertTrue(source.contains("store.removeArtifacts(at: path)"))
        let installCase = source.components(separatedBy: "case \"--install-file\":").dropFirst()
            .first?.components(separatedBy: "case \"--remove-file\":").first ?? ""
        XCTAssertFalse(installCase.isEmpty, "--install-file の分岐を読めていない（pin が空振りする）")
        XCTAssertFalse(installCase.contains("removeItem(atPath: path)"))
    }
}
#endif
