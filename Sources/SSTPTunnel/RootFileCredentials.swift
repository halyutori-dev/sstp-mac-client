// RootFileCredentials.swift — 案 A: root 専用 0600 ファイルから資格情報を読む。
//
// ★ なぜ候補パスを順に試すのか（実測に基づく設計）:
//
//   システム拡張は root で動くが **sandbox の中に居る**。「root なら任意のパスを
//   読める」は成り立たない（実測: root でも利用者の group container へ書くと
//   EPERM。docs/gui.md 潰れた経路 4）。**どのパスなら読めるかは実測でしか決まらない。**
//
//   probe ビルドでは測れない（notarize されていない拡張は有効化できない。
//   実測 2026-08-31: FAILED CODE_SIGNATURE_INVALID）。だから
//   **出荷版が候補を順に試し、どれで読めたかを記録する**。
//   これで「測定」と「実装」が同じコードになり、測るために別物を作る必要がない。
//
// ★ 秘密の扱い: 読んだバイトは `InMemoryCredential` に渡してそこでゼロ消去する。
//   ログに出すのは path / 成否 / errno / 長さだけ。値は 1 バイトも出さない。
//
// ★ 権限の確認: 0600 root:wheel でないファイルは**使わない**。
//   「読めた」を「安全だった」と読み替えない — 誰でも書けるファイルから
//   資格情報を受け取ったら、それは資格情報の注入経路になる。

import Foundation
import SSTPCore
import os

enum RootFileCredentials {

    struct Outcome {
        let credential: InMemoryCredential?
        /// 読めたパス（読めなかった場合は nil）。
        let path: String?
        /// 候補ごとの結果。**非秘密のみ**。診断と報告に使う。
        let attempts: [String]
    }

    /// 候補を順に試す。最初に**検証まで通った**ものを使う。
    static func resolve(expectedUsername: String,
                        log: Logger) -> Outcome {
        var attempts: [String] = []
        for dir in CredentialFilePaths.candidateDirectories {
            let path = "\(dir)/\(CredentialFilePaths.credentialFileName)"
            switch load(path: path, expectedUsername: expectedUsername) {
            case .success(let cred):
                attempts.append("\(path) OK")
                log.notice("資格情報ファイルから読めた path=\(path, privacy: .public)")
                return Outcome(credential: cred, path: path, attempts: attempts)
            case .failure(let error):
                // ★ 「無い」と「あるが使えない」を区別して記録する。
                //   区別しないと、置き場所の間違いと権限の間違いが同じに見える。
                let note = "\(path) \(shortReason(error))"
                attempts.append(note)
                log.notice("資格情報ファイル: \(note, privacy: .public)")
            }
        }
        return Outcome(credential: nil, path: nil, attempts: attempts)
    }

    /// 1 つのパスを読む。権限まで確認する。
    static func load(path: String,
                     expectedUsername: String) -> Result<InMemoryCredential, CredentialFileError> {
        // ── ★ 検査は **open した fd に対して** 行う（stat してから open すると、
        //   その間に差し替えられる = TOCTOU）。`O_NOFOLLOW` で symlink 経由の
        //   すり替えも塞ぐ。`O_CLOEXEC` は子プロセスへ漏らさないため。
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .failure(.unreadable(path: path, errno: errno)) }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            return .failure(.unreadable(path: path, errno: errno))
        }
        // ★ 通常ファイルであることを要求する。FIFO を置かれると read が永久に
        //   ブロックし、接続が「無言で止まる」形になる。
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .failure(.notRegularFile(path: path))
        }
        let mode = st.st_mode & 0o777
        let owner = Int(st.st_uid)
        guard mode == 0o600, owner == 0 else {
            return .failure(.wrongPermissions(path: path,
                                              mode: String(mode, radix: 8),
                                              owner: owner))
        }

        // 上限まで読む。上限を超える入力は parse 前に拒否する。
        var buffer = [UInt8](repeating: 0, count: CredentialFileRecord.maxBytes + 1)
        let n = buffer.withUnsafeMutableBytes { raw -> Int in
            read(fd, raw.baseAddress, raw.count)
        }
        guard n >= 0 else { return .failure(.unreadable(path: path, errno: errno)) }
        guard n > 0 else { return .failure(.empty(path: path)) }
        guard n <= CredentialFileRecord.maxBytes else {
            for i in buffer.indices { buffer[i] = 0 }
            return .failure(.tooLarge(path: path, bytes: n))
        }
        var bytes = Array(buffer[0..<n])
        // 読み取りバッファはここでゼロ消去する（秘密が載っている）。
        for i in buffer.indices { buffer[i] = 0 }

        defer { for i in bytes.indices { bytes[i] = 0 } }
        do {
            let (user, secret) = try CredentialFileRecord.decode(bytes, path: path,
                                                                 expectedUsername: expectedUsername)
            // InMemoryCredential が所有し、deinit でゼロ消去する。
            return .success(InMemoryCredential(username: user, bytes: secret))
        } catch let e as CredentialFileError {
            return .failure(e)
        } catch {
            return .failure(.malformed(path: path, why: "\(error)"))
        }
    }

    /// 記録用の短い理由。**値も長さの詳細も出さない。**
    private static func shortReason(_ e: CredentialFileError) -> String {
        switch e {
        case .unreadable(_, let errno): return "unreadable(errno=\(errno))"
        case .empty: return "empty"
        case .tooLarge(_, let n): return "tooLarge(\(n)B)"
        case .notRegularFile: return "notRegularFile"
        case .malformed(_, let why): return "malformed(\(why))"
        case .usernameMismatch: return "usernameMismatch"
        case .wrongPermissions(_, let mode, let owner): return "badPerms(mode=\(mode),uid=\(owner))"
        }
    }
}
