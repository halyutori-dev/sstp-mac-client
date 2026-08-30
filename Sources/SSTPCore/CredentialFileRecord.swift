// CredentialFileRecord.swift — 案 A（root 専用ファイル）の中身の形。
//
// ★ 形を `ProviderMessage` の framing に揃える理由:
//   同じ資格情報を運ぶのに 2 つの形を作るとドリフトする。あちらは既に
//   固定長ヘッダ・上限チェック・非空検査を持ち、**秘密を String にしない**
//   規律も守っている。ファイルにもそれを使う。
//
//     layout: [0] version(1) [1] type [2..3] userLen(BE) [4..5] secretLen(BE)
//             [6..] user utf8 || secret bytes
//
// ★ username をファイルに入れる理由: 拡張は `providerConfiguration` から
//   username を知っているので、**ファイルの中身と一致するか確かめられる**。
//   一致しない資格情報で認証を試すと、サーバ側でアカウントロックを招きうる。
//
// ★ このファイルは root 専用 0600 で置く。読み手（拡張）は root で動く。
//   ⇒ 秘密の保護は POSIX DAC が担う（カーネルが強制する。直接測れる）。
//     保存時の暗号化は失う。FileVault が全体を守るが、バックアップは露出面になる。
//     このトレードオフは docs/limitations.md に書く。

import Foundation

public enum CredentialFileError: Error, CustomStringConvertible, Equatable {
    case unreadable(path: String, errno: Int32)
    case empty(path: String)
    case tooLarge(path: String, bytes: Int)
    case malformed(path: String, why: String)
    case usernameMismatch(expected: String, found: String)
    case wrongPermissions(path: String, mode: String, owner: Int)

    public var description: String {
        switch self {
        case .unreadable(let p, let e):
            return "資格情報ファイルを読めない: \(p) (errno \(e))"
        case .empty(let p):
            return "資格情報ファイルが空: \(p)"
        case .tooLarge(let p, let n):
            return "資格情報ファイルが大きすぎる: \(p) (\(n) バイト)"
        case .malformed(let p, let why):
            return "資格情報ファイルの形式が不正: \(p) (\(why))"
        case .usernameMismatch(let e, let f):
            // ★ 値は出さない。長さだけ。
            return "ファイルの username が構成と一致しない（構成 \(e.count) 文字 / ファイル \(f.count) 文字）"
        case .wrongPermissions(let p, let mode, let owner):
            return "資格情報ファイルの権限が想定外: \(p) (mode \(mode), uid \(owner))"
        }
    }
}

public enum CredentialFileRecord {

    /// 上限。`ProviderMessage` と同じ値を使う（別に持つとドリフトする）。
    public static var maxBytes: Int { ProviderMessage.maxTotal }

    /// 書き込む中身を組む。秘密は複製せず、呼び出し側の所有物のまま渡す。
    public static func encode(username: String, secret: [UInt8]) throws -> [UInt8] {
        try ProviderMessage.encodeCredential(username: username, secret: secret)
    }

    /// 読んだバイト列を検証して (username, secret) に分ける。
    ///
    /// ★ `expectedUsername` を渡すと一致を確かめる。空なら確かめない
    ///   （構成側に username が無い場合）。
    public static func decode(_ bytes: [UInt8], path: String,
                              expectedUsername: String) throws -> (username: String, secret: [UInt8]) {
        guard !bytes.isEmpty else { throw CredentialFileError.empty(path: path) }
        guard bytes.count <= maxBytes else {
            throw CredentialFileError.tooLarge(path: path, bytes: bytes.count)
        }
        let decoded: ProviderMessage.Decoded
        do {
            decoded = try ProviderMessage.decode(bytes)
        } catch {
            // ★ 例外の中身に秘密は入らない（ProviderMessageError は長さと型だけ）。
            throw CredentialFileError.malformed(path: path, why: "\(error)")
        }
        guard decoded.kind == .credential else {
            throw CredentialFileError.malformed(path: path, why: "type=\(decoded.kind)")
        }
        if !expectedUsername.isEmpty, decoded.username != expectedUsername {
            throw CredentialFileError.usernameMismatch(expected: expectedUsername,
                                                       found: decoded.username)
        }
        return (decoded.username, decoded.secret)
    }
}
