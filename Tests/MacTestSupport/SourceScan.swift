// SourceScan.swift — テスト用のソース走査ヘルパ（W1-7b の source-scan pin が使う）。
//
// 走査系の検査は「対象 0 件でも緑」になるのが典型の失敗なので、
// 呼び出し側が件数下限を assert できるように `files` / `totalLines` を公開する。

import Foundation

public struct ScannedFile {
    public let relativePath: String
    public let lines: [String]
    public init(relativePath: String, lines: [String]) { self.relativePath = relativePath; self.lines = lines }
}

public struct SourceScan {
    public let root: URL
    public let files: [ScannedFile]

    public var totalLines: Int { files.reduce(0) { $0 + $1.lines.count } }

    public init(root: URL) throws {
        self.root = root
        var collected: [ScannedFile] = []
        let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey])
        guard let enumerator else {
            throw NSError(domain: "SourceScan", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "走査できない: \(root.path)"])
        }
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            collected.append(ScannedFile(relativePath: relative, lines: text.components(separatedBy: "\n")))
        }
        self.files = collected.sorted { $0.relativePath < $1.relativePath }
    }

    /// 行コメントだけを除く（禁止トークンを説明する文章自体が引っかかるのを避ける）。
    /// ブロックコメントは扱わないので、禁止トークンを `/* */` に書かないこと。
    public static func isComment(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
    }

    /// `challenge` / `nonce` と名の付く宣言に 8 バイト以上のバイト列リテラルが
    /// 埋め込まれていないか調べる。宣言は複数行にまたがるので、宣言行から
    /// 対応する `]` までを 1 つの初期化子として見る。
    public func challengeNonceByteLiterals() -> [String] {
        var hits: [String] = []
        let namePattern = try! NSRegularExpression(
            pattern: #"(let|var)\s+\w*([Cc]hallenge|[Nn]once)\w*\s*(:\s*[^=]+)?=\s*\["#)
        let hexByte = try! NSRegularExpression(pattern: #"0x[0-9A-Fa-f]{1,2}\b"#)

        for file in files {
            var index = 0
            while index < file.lines.count {
                let line = file.lines[index]
                if !Self.isComment(line),
                   namePattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    // 初期化子だけを角括弧の深さで追う。
                    // ここは一度間抜けに書いた: 宣言行に最初に現れる `]` で打ち切っていたため、
                    // `let fixedPeerChallenge: [UInt8] = [` の型注釈の `]` で即終了し、
                    // バイト列を 1 つも見ないまま「違反なし」と判定していた（decoy で発覚）。
                    guard let equals = line.range(of: "=") else { index += 1; continue }
                    var initializer = String(line[equals.upperBound...])
                    var depth = initializer.filter { $0 == "[" }.count
                        - initializer.filter { $0 == "]" }.count
                    var cursor = index
                    while depth > 0, cursor + 1 < file.lines.count, cursor < index + 64 {
                        cursor += 1
                        let next = file.lines[cursor]
                        initializer += next
                        depth += next.filter { $0 == "[" }.count - next.filter { $0 == "]" }.count
                    }
                    let count = hexByte.numberOfMatches(
                        in: initializer, range: NSRange(initializer.startIndex..., in: initializer))
                    if count >= 8 {
                        hits.append("\(file.relativePath):\(index + 1): "
                                    + "challenge/nonce 名の宣言に \(count) バイトのリテラル")
                    }
                    index = cursor
                }
                index += 1
            }
        }
        return hits
    }
}
