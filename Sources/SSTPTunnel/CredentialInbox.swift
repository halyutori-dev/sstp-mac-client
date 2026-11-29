// CredentialInbox.swift — 拡張がメモリ上だけで持つ資格情報（`InMemoryCredential`）。
//
// ★ `InMemoryCredential` は rootFile / keychainReference lane が解決した秘密の入れ物として
//   実行時に使われる。
//
// ★ 秘密はプロセス内のみ。ディスクにもログにも出さない。deinit でゼロ消去する。

import Foundation
import SSTPCore

/// プロセス内にだけ持つ資格情報。`deinit` でゼロ消去する。
final class InMemoryCredential: CredentialProvider {
    let username: String
    private var bytes: [UInt8]

    /// 所有権を移す init（唯一の初期化子）。Array は copy-on-write なので、値渡しの
    /// 初期化子（削除済みの `bytes:` 版）に渡した後で呼び出し側が自分の変数を
    /// ゼロ消去しても、それは**別バッファへの複製**を消すだけで、保持側の実体は
    /// 消えない（本物の秘密は deinit まで生き残る）。
    ///
    /// ここでは呼び出し側の `inout` 変数をこの init の中で空配列へ
    /// 差し替える。代入だけなら既存バッファを書き換えないので複製は
    /// 起きず、差し替え後は `self.bytes` がその場で唯一の所有者になる
    /// （呼び出し側は自分でゼロ消去する必要がない — deinit に一本化）。
    init(username: String, consuming bytes: inout [UInt8]) {
        self.username = username
        self.bytes = bytes
        bytes = []
    }

    deinit {
        zeroize(&bytes)
    }

    func withSecret<R>(_ body: (borrowing SecretBytes) throws -> R) throws -> R {
        try body(SecretBytes(bytes))
    }
}
