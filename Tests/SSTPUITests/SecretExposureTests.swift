// SecretExposureTests.swift — U1。合成の「パスワードらしい文字列」を、呼び出し側が
// 入れうる**すべての面**（address / dns / configBlocked の reason / エラーの detail）に
// 流し込み、レンダリング結果に何が出て何が出ないのかを**実際の振る舞いのまま**固定する。
//
// ★正直に書くこと:
//   契約を読むと `detail` は **意図的に echo する**。
//     * `sessionEstablished` → "アドレス \(address) / DNS \(dns…)"
//     * `configBlocked`      → reason そのまま
//     * `failed`             → error.message（付随値を補間する case が 6 つある）
//   したがって「detail に秘密は出ない」と assert するのは**嘘のテスト**になる。
//   ここで固定するのは次の 2 つ:
//     (1) `title` / `symbol` / `actionTitle` は呼び出し側の文字列を**一切** echo しない
//         （メニューバーに秘密が出る経路は存在しない）
//     (2) `detail` は echo する。**ゆえに呼び出し側は detail 系の面に秘密を置いてはならない**
//         — この事実を pin しておくことが、将来「エラー詳細に受信バイトを丸ごと入れる」
//         実装を止める根拠になる。もし将来 detail を redact するなら、
//         このテストが落ちるので、意図的な変更として書き換えることになる。
//
// 秘密そのものの器は `SSTPCore.SecretBytes`（~Copyable なので文字列補間にも Codable にも
// 載らない）。UI 側には秘密を運ぶ型が**無い**ことも、スナップショットのフィールド名を
// 走査して固定する。

import XCTest
import SSTPCore
@testable import SSTPUI

final class SecretExposureTests: XCTestCase {

    /// 混入したら一目で分かる合成値。**本番の資格情報ではない**（I4）。
    static let sentinel = "synthetic-pw-DO-NOT-LEAK"

    /// 呼び出し側の文字列が入りうる面すべてに sentinel を差した状態。
    private static var statesCarryingTheSentinel: [(label: String, state: TunnelUIState)] {
        var out: [(String, TunnelUIState)] = [
            ("configBlocked(reason:)", .configBlocked(reason: sentinel)),
            ("sessionEstablished(scope:subnet)",
             UIFixtures.established(scope: UIFixtures.subnetScope,
                                    address: sentinel, dns: [sentinel])),
            ("sessionEstablished(scope:all)",
             UIFixtures.established(scope: .all, address: sentinel, dns: [sentinel])),
            ("sessionEstablished(scope:none)",
             UIFixtures.established(scope: .noRoutes, address: sentinel, dns: [sentinel])),
        ]
        for f in UIFixtures.allErrors(detail: sentinel) {
            out.append(("failed(.\(f.caseName))", .failed(f.error)))
        }
        return out.map { (label: $0.0, state: $0.1) }
    }

    // MARK: - 1. タイトル・アイコン・ボタン文言には絶対に出ない

    /// メニューバーは常に見えている面。ここに呼び出し側の文字列が出る経路が
    /// **1 つも無い**ことを固定する。
    /// 防ぐ失敗: エラー詳細をタイトルに昇格させる「親切な」変更で、
    /// サーバ応答（や誤って入れられた秘密）が画面に常時表示される。
    func testNoRenderedTitleOrSymbolOrActionTitleEverEchoesCallerSuppliedText() {
        let cases = Self.statesCarryingTheSentinel
        // 観測の床: 17 面（configBlocked + established×3 + エラー 13）を実際に流したこと。
        XCTAssertEqual(cases.count, 17, "sentinel を流す面が減っている: \(cases.map(\.label))")

        for c in cases {
            let p = TunnelCopy.present(c.state)
            XCTAssertFalse(p.title.contains(Self.sentinel),
                           "\(c.label) のタイトルに呼び出し側の文字列が出た: \(p.title)")
            XCTAssertFalse(p.symbol.contains(Self.sentinel), c.label)
            XCTAssertFalse(p.actionTitle.contains(Self.sentinel), c.label)
        }
    }

    /// sentinel が本当に「検出できる文字列」であることの確認。
    /// 空文字や、たまたま契約側の文言に含まれる語を sentinel にしてしまうと、
    /// 上のテストは全面で空振りするか全面で落ちる。
    func testTheSentinelIsDetectableAndDoesNotCollideWithTheContractsOwnCopy() {
        XCTAssertFalse(Self.sentinel.isEmpty)
        for f in UIFixtures.all {
            let p = TunnelCopy.present(f.state)
            XCTAssertFalse(p.title.contains(Self.sentinel), f.label)
            XCTAssertFalse(p.detail.contains(Self.sentinel),
                           "sentinel が契約側の固定文言に含まれている（検出器が使えない）")
        }
        // 逆向き: detail に echo される面では、実際に sentinel が現れる（次節が空振りしない）。
        XCTAssertTrue(TunnelCopy.present(.configBlocked(reason: Self.sentinel))
                        .detail.contains(Self.sentinel))
    }

    // MARK: - 2. detail は echo する（＝呼び出し側が秘密を置いてはならない面）

    /// アドレスと DNS は detail にそのまま出る。**仕様である**（ユーザーが確認する情報）。
    /// ゆえに: 呼び出し側は address / dns に秘密を入れてはならない。
    func testTheDetailLineEchoesTheAddressAndDNSVerbatimSoCallersMustNotPutSecretsThere() {
        for scope in [RouteScope.all, UIFixtures.subnetScope, .noRoutes] {
            let p = TunnelCopy.present(
                UIFixtures.established(scope: scope, address: Self.sentinel,
                                       dns: [Self.sentinel]))
            XCTAssertTrue(p.detail.contains(Self.sentinel),
                          "address / dns が detail に出ていない（契約が変わったなら "
                          + "このテストのコメントごと書き換えること）: \(p.detail)")
            // 2 箇所（アドレスと DNS）に出る。片方だけになったら契約が変わった。
            XCTAssertEqual(p.detail.components(separatedBy: Self.sentinel).count - 1, 2,
                           "address と DNS の両方が出ていない: \(p.detail)")
        }
    }

    /// `configBlocked` の reason も detail にそのまま出る。
    func testTheConfigBlockedReasonIsEchoedVerbatim() {
        XCTAssertEqual(TunnelCopy.present(.configBlocked(reason: Self.sentinel)).detail,
                       Self.sentinel)
    }

    /// エラーの付随値を echo する case は**ちょうど 6 つ**。
    /// 新しく補間を足した人は、ここへ来て「この面に秘密が来ないか」を考えることになる。
    func testExactlyTheSixDocumentedErrorCasesEchoTheirDetailIntoTheRenderedText() {
        let expectedEchoing: Set<String> = [
            "cannotReachServer", "serverRefused", "accountRejected",
            "serverWantsWeakerAuth", "negotiationFailed", "unexpected",
        ]

        var actualEchoing: Set<String> = []
        for f in UIFixtures.allErrors(detail: Self.sentinel) {
            let detail = TunnelCopy.present(.failed(f.error)).detail
            if detail.contains(Self.sentinel) { actualEchoing.insert(f.caseName) }
            // 代表値の宣言（echoesDetail）と実測が一致していること。
            XCTAssertEqual(detail.contains(Self.sentinel), f.echoesDetail,
                           "\(f.caseName) の echo 有無が代表値の宣言と違う: \(detail)")
        }
        XCTAssertEqual(actualEchoing, expectedEchoing,
                       "付随値を画面に出すエラーの集合が変わった。"
                       + "この面には呼び出し側が秘密を置いてはならない")
        // 床: 6 件・0 件どちらの退行も検出する。
        XCTAssertEqual(actualEchoing.count, 6)
        XCTAssertEqual(UIFixtures.allErrors().count - actualEchoing.count, 7)
    }

    // MARK: - 3. UI 側に秘密を運ぶ型が無いこと

    /// `TunnelSnapshot` のフィールドを走査し、秘密を運べる名前が無いことと、
    /// フィールド集合そのものを固定する。
    /// フィールドが増えたらここが落ち、「その値は画面に出るのか」を考えることになる。
    func testTheSnapshotHasNoFieldThatCouldCarryASecret() throws {
        let source = try ContractSource.text(of: "Sources/SSTPUI/UIState.swift")
        let props = try ContractSource.declaredStoredPropertyNames(ofStruct: "TunnelSnapshot",
                                                                  in: source)
        XCTAssertEqual(props, ["phase", "address", "dns", "establishedAtWall",
                               "liveness", "lastError", "scope"],
                       "TunnelSnapshot のフィールドが変わった: \(props)")

        let secretish = ["password", "secret", "passphrase", "token", "credential", "pin"]
        for p in props {
            let lower = p.lowercased()
            for word in secretish {
                XCTAssertFalse(lower.contains(word),
                               "\(p) は秘密を運べる名前 — UI のスナップショットに秘密を載せない")
            }
        }
    }

    /// プロパティ走査そのものの decoy。合成 struct を食わせて、
    /// (a) 本当に名前を読んでいる (b) 秘密らしい名前を検出できる ことを確認する。
    func testThePropertyScannerActuallyFindsASecretishField() throws {
        let synthetic = """
        public struct Decoy: Sendable {
            public var phase: Int
            public var password: String
            public var routed: Bool

            public init(phase: Int, password: String, routed: Bool) {
                self.phase = phase
                self.password = password
                self.routed = routed
            }
        }
        """
        let props = try ContractSource.declaredStoredPropertyNames(ofStruct: "Decoy",
                                                                   in: synthetic)
        XCTAssertEqual(props, ["phase", "password", "routed"])
        XCTAssertTrue(props.contains { $0.lowercased().contains("password") },
                      "秘密らしいフィールドを検出できていない")

        // 走査できない場合は「0 件で緑」ではなく throw。
        XCTAssertThrowsError(try ContractSource.declaredStoredPropertyNames(ofStruct: "NoSuch",
                                                                            in: synthetic))
        XCTAssertThrowsError(try ContractSource.declaredStoredPropertyNames(
            ofStruct: "Empty", in: "public struct Empty {\n    public init() {}\n}"))
    }

    /// 詳細行は複数行になりうる（経路の範囲の説明が改行で足される）が、
    /// タイトルは 1 行のまま。改行を挟んで秘密をタイトル行に押し出す経路が無いこと。
    func testASentinelWithNewlinesCannotBeSmuggledIntoTheTitleLine() {
        let nasty = "\(Self.sentinel)\n\(Self.sentinel)"
        for state in [TunnelUIState.configBlocked(reason: nasty),
                      UIFixtures.established(scope: UIFixtures.subnetScope,
                                             address: nasty, dns: []),
                      .failed(.cannotReachServer(detail: nasty))] {
            let p = TunnelCopy.present(state)
            XCTAssertFalse(p.title.contains("\n"), "タイトルに改行が入った: \(p.title)")
            XCTAssertFalse(p.title.contains(Self.sentinel), p.title)
        }
    }
}
