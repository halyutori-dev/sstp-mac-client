// CredentialInbox.swift — アプリから XPC 経路で届く資格情報の受け口。
//
// ★ なぜ要るか（実測で確定）: 拡張は **root (euid=0)** で動くので、アプリが login
//   キーチェーンに置いた項目は解決できない（`errSecItemNotFound` -25300。参照自体は
//   届いている: ref.len=135）。だから資格情報はアプリから NE の XPC で受け取る。
//
// ★ 既知の限界を隠さない: この経路は**アプリが動いているときだけ**成立する。
//   on-demand や再接続でアプリ不在のまま起動された場合、ここは埋まらないので
//   認証まで進めない。それを解くには System キーチェーン（root 権限）が要る。
//   埋まらないときは**待って諦める**。「資格情報が無い」を「認証不要」に読み替えない。
//
// ★ 秘密はプロセス内のみ。ディスクにもログにも出さない。deinit でゼロ消去する。

import Foundation
import SSTPCore

/// プロセス内にだけ持つ資格情報。`deinit` でゼロ消去する。
final class InMemoryCredential: CredentialProvider {
    let username: String
    private var bytes: [UInt8]

    init(username: String, bytes: [UInt8]) {
        self.username = username
        self.bytes = bytes
    }

    deinit {
        for i in bytes.indices { bytes[i] = 0 }
    }

    func withSecret<R>(_ body: (borrowing SecretBytes) throws -> R) throws -> R {
        try body(SecretBytes(bytes))
    }
}

/// 受け口。`handleAppMessage` が置き、セッション開始側が取る。
/// ロックで守った箱をポーリングする形にしてある（continuation + timeout より
/// 明らかに正しく、拡張のライフサイクルで取りこぼしが起きない）。
final class CredentialInbox {
    private let lock = NSLock()
    private var pending: InMemoryCredential?

    /// アプリから届いた。既に入っていれば上書きする（再送を受け付ける）。
    func deliver(_ credential: InMemoryCredential) {
        lock.lock(); pending = credential; lock.unlock()
    }

    private func take() -> InMemoryCredential? {
        lock.lock(); defer { lock.unlock() }
        let c = pending
        pending = nil
        return c
    }

    /// 期限まで待って取り出す。**時間切れは nil を返す**（例外にしない。
    /// 呼び出し側が「無いまま進む」を選べないよう、戻り値で強制する）。
    func wait(until deadline: ContinuousClock.Instant) async -> InMemoryCredential? {
        while ContinuousClock.now < deadline {
            if let c = take() { return c }
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return nil }
        }
        return take()
    }
}
