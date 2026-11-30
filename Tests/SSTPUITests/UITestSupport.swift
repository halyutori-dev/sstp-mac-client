// UITestSupport.swift — U1 の共有足場。
//
// ここには「被検体」を一切置かない。置くのは
//   1. 11 状態の代表値（routed 両方を含めて 12 表示）
//   2. 13 エラーの代表値
//   3. 凍結契約のソースを機械的に読む pin 用スキャナ
//   4. 注入用の可変時計（sleep を使わずに時間を進める箱）
//   5. 決定性の検査（本物と decoy に同じ手続きを掛けるための helper）
// だけ。
//
// 代表値を **名前付き**で持つ理由: 「代表値を書き忘れた case」を数の一致だけで検出すると、
// case を 1 つ足して代表値を 1 つ足し忘れ、別の case の代表値を 2 つ書いた場合に緑になる。
// 名前の集合をソースと突き合わせれば、その抜け道は塞がる。

import XCTest
import MacTestSupport
import SSTPCore
@testable import SSTPUI

// MARK: - 注入する可変時計

/// `sleep` を一切使わずに `now` を進めるための箱。
/// D9 のテストはこれを進めるだけで alive → noResponse → failed を歩けなければならない。
@MainActor
final class MutableClock {
    private(set) var instant: ContinuousClock.Instant

    init(_ start: ContinuousClock.Instant) { instant = start }

    func set(_ i: ContinuousClock.Instant) { instant = i }
    func advance(by d: Duration) { instant = instant.advanced(by: d) }
}

// MARK: - 代表値

enum UIFixtures {

    /// `TunnelSnapshot.establishedAtWall` に入れる固定の壁時計。
    /// **`TunnelUIState` はもう `since` を持たない**（reducer から `Date()` を消すために
    /// リードが削除。旧形は同じ (snapshot, now) でも state の等価性が壊れていた）。
    /// snapshot 側のフィールドは残っているので、テストは固定値で埋めて実時間から切り離す。
    static let establishedAtWall = Date(timeIntervalSince1970: 1_700_000_000)

    static let address = "10.255.0.16"
    static let dns = ["10.255.0.1", "8.8.8.8"]

    /// 代表の VPN 内部レンジ。実測値（払い出し 10.255.0.16）から導かれる /16。
    static let subnetScope = RouteScope.subnet(cidr: "10.255.0.0/16")

    static func established(scope: RouteScope,
                            liveness: LivenessBadge = .alive,
                            address: String = UIFixtures.address,
                            dns: [String] = UIFixtures.dns) -> TunnelUIState {
        .sessionEstablished(address: address, dns: dns, liveness: liveness, scope: scope)
    }

    struct StateFixture {
        /// ソースの case 名。pin がソースと突き合わせる鍵。
        let caseName: String
        /// 表示の識別ラベル（`sessionEstablished` は routed で 2 つに分かれる）。
        let label: String
        let state: TunnelUIState
    }

    /// **13 個**: 11 case の代表値 + `sessionEstablished` の経路 3 範囲。
    /// 範囲を 1 つしか並べないと「すべて同じアイコン・同じ警告で描く」嘘を検出できない。
    static let all: [StateFixture] = [
        .init(caseName: "loading", label: "loading", state: .loading),
        .init(caseName: "notConfigured", label: "notConfigured", state: .notConfigured),
        .init(caseName: "configBlocked", label: "configBlocked",
              state: .configBlocked(reason: "システム設定で許可されていません")),
        .init(caseName: "off", label: "off", state: .off),
        .init(caseName: "armed", label: "armed", state: .armed),
        .init(caseName: "connecting", label: "connecting",
              state: .connecting(stage: .ipcp)),
        .init(caseName: "sessionEstablished", label: "sessionEstablished(scope:all)",
              state: established(scope: .all)),
        .init(caseName: "sessionEstablished", label: "sessionEstablished(scope:subnet)",
              state: established(scope: subnetScope)),
        .init(caseName: "sessionEstablished", label: "sessionEstablished(scope:none)",
              state: established(scope: .noRoutes)),
        .init(caseName: "reconnecting", label: "reconnecting",
              state: .reconnecting(attempt: 2, of: 3)),
        .init(caseName: "disconnecting", label: "disconnecting", state: .disconnecting),
        .init(caseName: "autoConnectDisabledByLoopGuard",
              label: "autoConnectDisabledByLoopGuard",
              state: .autoConnectDisabledByLoopGuard),
        .init(caseName: "failed", label: "failed",
              state: .failed(.credentialsRejected)),
    ]

    /// **case ごとに 1 つだけ**の代表（宣言順、最初に現れたもの）。
    ///
    /// なぜ要るか: アイコンの単射性は「**状態 case** を見分けられること」の話で、
    /// 同じ case の付随値どうしを見分ける話ではない。`sessionEstablished` の
    /// `all` と `subnet` は**どちらも正常**なので、別のアイコンを与えたら
    /// 「健全さに差がある」という嘘になる（利用者が報告した欠陥はまさにそれ）。
    static var oneRepresentativePerCase: [StateFixture] {
        var seen = Set<String>()
        return all.filter { seen.insert($0.caseName).inserted }
    }

    struct ErrorFixture {
        let caseName: String
        let error: TunnelUIError
        /// 付随値の文字列を `message` にそのまま echo する case か。
        /// 秘密混入のテストがこの集合を pin する（echo する面に秘密を置いてはならない）。
        let echoesDetail: Bool
    }

    /// 13 case すべての代表値。付随値には `detail` を差し込む（既定は無害な文字列）。
    static func allErrors(detail: String = "SYNTHETIC-DETAIL") -> [ErrorFixture] {
        [
            .init(caseName: "offline", error: .offline, echoesDetail: false),
            .init(caseName: "cannotReachServer",
                  error: .cannotReachServer(detail: detail), echoesDetail: true),
            .init(caseName: "cannotVerifyServer",
                  error: .cannotVerifyServer, echoesDetail: false),
            .init(caseName: "serverAcceptedButNoSession",
                  error: .serverAcceptedButNoSession, echoesDetail: false),
            .init(caseName: "serverRefused",
                  error: .serverRefused(detail: detail), echoesDetail: true),
            .init(caseName: "credentialsRejected",
                  error: .credentialsRejected, echoesDetail: false),
            .init(caseName: "accountRejected",
                  error: .accountRejected(detail: detail), echoesDetail: true),
            .init(caseName: "serverWantsWeakerAuth",
                  error: .serverWantsWeakerAuth(method: detail), echoesDetail: true),
            .init(caseName: "negotiationFailed",
                  error: .negotiationFailed(stage: detail), echoesDetail: true),
            .init(caseName: "reconnectGaveUp", error: .reconnectGaveUp, echoesDetail: false),
            .init(caseName: "configurationBlocked",
                  error: .configurationBlocked, echoesDetail: false),
            .init(caseName: "autoConnectPaused",
                  error: .autoConnectPaused, echoesDetail: false),
            .init(caseName: "unexpected",
                  error: .unexpected(detail: detail), echoesDetail: true),
        ]
    }

    /// `sessionEstablished` から死活バッジだけを取り出す。
    /// `nil` は「確立状態ではない」という**別の事実**なので、呼び出し側は必ず区別すること。
    static func badge(of state: TunnelUIState) -> LivenessBadge? {
        if case .sessionEstablished(_, _, let badge, _) = state { return badge }
        return nil
    }

    /// 死活の判定結果を 1 行の文字列に落とす（歩みの比較を読みやすくするため）。
    /// 確立でも失敗でもない状態は、取り違えないように状態名をそのまま出す。
    static func rung(_ state: TunnelUIState) -> String {
        switch state {
        case .sessionEstablished(_, _, let badge, _): return "established:\(badge.rawValue)"
        case .failed(let e):                          return "failed:\(e.code)"
        default:                                      return "other:\(state)"
        }
    }
}

// MARK: - 重複検出（decoy でテスト可能な形にしておく）

/// 重複している要素を昇順で返す。空配列は「重複なし」。
/// **この関数自体を synthetic 入力で検査する**（定数 `[]` を返す実装は decoy テストで落ちる）。
func duplicatedValues(_ values: [String]) -> [String] {
    var seen = Set<String>()
    var dupes = Set<String>()
    for v in values {
        if !seen.insert(v).inserted { dupes.insert(v) }
    }
    return dupes.sorted()
}

// MARK: - 凍結契約のソーススキャナ（pin 用）

enum ContractSource {

    /// リポジトリのルート。`Tests/SSTPUITests/<this file>` から 3 つ上。
    static var repositoryRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url = url.deletingLastPathComponent() }
        return url
    }

    static func text(of relativePath: String) throws -> String {
        // SDK のソース（Sources/SSTPCore など）は SDK のリポジトリから読む。
        let url = try SDKLocation.url(relativePath)
        guard let s = try? String(contentsOf: url, encoding: .utf8), !s.isEmpty else {
            throw NSError(domain: "ContractSource", code: 1, userInfo: [
                NSLocalizedDescriptionKey:
                    "ソースが読めない: \(url.path) — pin が「見つからなかったから緑」になるのを禁止する",
            ])
        }
        return s
    }

    struct SwiftFile {
        let relativePath: String
        let text: String
        /// 行コメントを落とした本文。散文に書いた禁止語で pin が誤爆しないようにする。
        let code: String
    }

    static func swiftFiles(under relativeDirectory: String) throws -> [SwiftFile] {
        let root = try SDKLocation.url(relativeDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw NSError(domain: "ContractSource", code: 2, userInfo: [
                NSLocalizedDescriptionKey:
                    "走査対象が存在しない: \(root.path) — 0 件走査を緑にしてはならない",
            ])
        }
        var out: [SwiftFile] = []
        let enumerator = FileManager.default.enumerator(atPath: root.path)
        while let relative = enumerator?.nextObject() as? String {
            guard relative.hasSuffix(".swift") else { continue }
            let url = root.appendingPathComponent(relative)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { line -> String in
                    guard let r = line.range(of: "//") else { return String(line) }
                    return String(line[line.startIndex..<r.lowerBound])
                }
                .joined(separator: "\n")
            out.append(SwiftFile(relativePath: "\(relativeDirectory)/\(relative)",
                                 text: text, code: code))
        }
        return out.sorted { $0.relativePath < $1.relativePath }
    }

    /// `enum <name>` の宣言ブロックに並ぶ `case` の**名前**を、宣言順で返す。
    ///
    /// `var code { switch … case .offline: … }` の `case` を数えてしまうと数が倍になるので、
    /// 最初のメンバ宣言（var / func / static / init）に当たったところで打ち切る。
    static func declaredCaseNames(ofEnum name: String, in source: String) throws -> [String] {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: {
            $0.contains("enum \(name)") && $0.contains("{")
        }) else {
            throw NSError(domain: "ContractSource", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "enum \(name) の宣言が見つからない",
            ])
        }
        var names: [String] = []
        var i = start + 1
        let memberStarters = ["var ", "func ", "static ", "init", "public var ", "public func ",
                              "public static ", "public init", "subscript"]
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t == "}" { break }
            if memberStarters.contains(where: { t.hasPrefix($0) }) { break }
            if t.hasPrefix("case ") {
                let body = t.dropFirst("case ".count)
                let stop: Set<Character> = ["(", ":", " ", ",", "="]
                names.append(String(body.prefix { !stop.contains($0) }))
            }
            i += 1
        }
        guard !names.isEmpty else {
            throw NSError(domain: "ContractSource", code: 4, userInfo: [
                NSLocalizedDescriptionKey:
                    "enum \(name) の case を 1 つも読めなかった — 0 件を緑にしてはならない",
            ])
        }
        return names
    }

    /// 1 行から行コメントを落とす。
    static func stripComment(_ line: some StringProtocol) -> String {
        guard let r = line.range(of: "//") else { return String(line) }
        return String(line[line.startIndex..<r.lowerBound])
    }

    /// `enum <name> { … }` の**本体だけ**を、行コメントを落として返す。
    ///
    /// なぜファイル全体を grep しないのか:
    ///   契約側の散文には禁止語（例: `Date()`）が**説明として**書かれている。
    ///   ファイル全体を素で grep すると、コメントに反応して偽赤になるか、
    ///   誤爆を避けるために条件を緩めて偽緑になる。だから
    ///   (1) 走査範囲を宣言の brace 深度で括り、(2) さらにコメントを落とす、の二重で絞る。
    ///
    /// brace の深度はコメントを落とした行だけで数える（コメント内の `{` に釣られない）。
    /// 文字列リテラル内の brace は数えてしまうが、対象の契約にはそれが無いことを
    /// landmark アサーションで担保する（本体に期待するシンボルが見えることを確認する）。
    static func declarationBody(ofEnum name: String, in source: String) throws -> String {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: {
            $0.contains("enum \(name)") && $0.contains("{")
        }) else {
            throw NSError(domain: "ContractSource", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "enum \(name) の宣言が見つからない",
            ])
        }
        var depth = 0
        var body: [String] = []
        for index in start..<lines.count {
            let code = stripComment(lines[index])
            let opens = code.filter { $0 == "{" }.count
            let closes = code.filter { $0 == "}" }.count
            if index > start { body.append(code) }
            depth += opens - closes
            if index > start, depth <= 0 { break }
            if index == start, depth <= 0 {
                throw NSError(domain: "ContractSource", code: 8, userInfo: [
                    NSLocalizedDescriptionKey: "enum \(name) の本体が 1 行で閉じている",
                ])
            }
        }
        let text = body.joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "ContractSource", code: 9, userInfo: [
                NSLocalizedDescriptionKey:
                    "enum \(name) の本体が空 — 走査が空振りしたまま緑になるのを禁止する",
            ])
        }
        return text
    }

    /// 「渡されていない時計を読む」書き方の一覧。見つかった語を返す（空なら健全）。
    /// `Date(` は `Date()` も `Date(timeIntervalSince1970:)` も両方拾う。
    static let clockReadingTokens = [
        "Date(", "Date.now", "ContinuousClock.now", "SuspendingClock.now",
        "DispatchTime.now", "CFAbsoluteTimeGetCurrent", "mach_absolute_time",
        "NSDate(", "Timer.",
    ]

    static func clockReads(in body: String) -> [String] {
        clockReadingTokens.filter { body.contains($0) }
    }

    /// `struct <name>` のブロックに並ぶ `public var` の**プロパティ名**を返す。
    static func declaredStoredPropertyNames(ofStruct name: String,
                                            in source: String) throws -> [String] {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: {
            $0.contains("struct \(name)") && $0.contains("{")
        }) else {
            throw NSError(domain: "ContractSource", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "struct \(name) の宣言が見つからない",
            ])
        }
        var names: [String] = []
        var i = start + 1
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("public init") || t.hasPrefix("init") { break }
            if t.hasPrefix("public var ") {
                let body = t.dropFirst("public var ".count)
                let stop: Set<Character> = [":", " ", "="]
                names.append(String(body.prefix { !stop.contains($0) }))
            }
            i += 1
        }
        guard !names.isEmpty else {
            throw NSError(domain: "ContractSource", code: 6, userInfo: [
                NSLocalizedDescriptionKey:
                    "struct \(name) のプロパティを 1 つも読めなかった — 0 件を緑にしてはならない",
            ])
        }
        return names
    }
}

// MARK: - 決定性の検査（本物と decoy の両方に同じ手続きを掛ける）

/// `produce` を `reps` 回呼び、1 回目と違う結果が出た**最初の回**を返す（nil なら決定的）。
///
/// 本物の reducer と「自分で時計を読む偽 reducer」の両方に同じ手続きを掛けられる形に
/// しておくことが要点。検査そのものの検出力を常設のテストで確認できる。
func firstDisagreement<T: Equatable>(reps: Int, _ produce: () -> T) -> Int? {
    let reference = produce()
    for i in 0..<reps where produce() != reference { return i }
    return nil
}
