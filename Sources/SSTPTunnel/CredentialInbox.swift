// CredentialInbox.swift — アプリから XPC 経路で届く資格情報の受け口。
//
// ★ v22 production は root 専用ファイル経路だけを使う。この inbox は将来の
//   provider-message 再検証用の隔離部品として残すが、現行 runtime からは到達不能。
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

/// 受け口。`startTunnel(options:)` が置き、セッション開始側が取る。
/// ロックで守った箱をポーリングする形にしてある（continuation + timeout より
/// 明らかに正しく、拡張のライフサイクルで取りこぼしが起きない）。
final class CredentialInbox {
    private let lock = NSLock()
    private var pending: InMemoryCredential?

    /// アプリから届いた。既に入っていれば上書きする（再送を受け付ける）。
    func deliver(_ credential: InMemoryCredential) {
        lock.lock(); pending = credential; lock.unlock()
    }

    /// Discard a credential left by an earlier/aborted start. This is deliberately
    /// idempotent so every provider lifecycle boundary can call it.
    func clear() {
        lock.lock(); pending = nil; lock.unlock()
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
