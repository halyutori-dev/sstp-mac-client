// AuthenticatorResponse.swift — W1-7b: サーバの Authenticator Response と、その唯一の比較経路。
//
// ★ この設計における唯一のエンドツーエンドのサーバ認証 ★
// CONTEXT §4.1 の実測どおり VPN Azure リレーは `*.vpnazure.net` の正規証明書で **TLS を終端**する。
// つまり外側 TLS は「リレーに繋がっている」ことしか証明しない。**サーバが本当にパスワードを
// 知っているか**を確かめるのは RFC 2759 §8.7 の Authenticator Response（`S=<40 hex>`）だけである。
// 多くの移植は `S=` を parse して**比較しない**。それは「なりすましリレーを無言で受理する」と同義。
//
// 構造的な強制（コメントや規約ではなく型で）:
//   - `Equatable` に**適合させない** → `==` で比較する経路がコンパイルできない。
//   - 中身は `private` かつ同一ファイル内 → 比較は定数時間の `matches(_:)` ただ 1 つ。
//   - `Codable` / `CustomStringConvertible` にも適合させない → ログに素で載らない。

import Foundation

enum ConstantTime {
    /// 定数時間比較。**途中で return しない**（一致した位置の情報を実行時間に漏らさない）。
    /// 長さは秘密ではない（`S=` は常に 42 バイト）ので長さの不一致だけは先に落とす。
    @inline(never)
    static func equals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for index in a.indices {
            diff |= a[index] ^ b[index]
        }
        return diff == 0
    }
}

/// RFC 2759 §8.7 の Authenticator Response: ASCII 42 バイト = `"S="` + 大文字 16 進 40 桁。
public struct AuthenticatorResponse: Sendable {
    /// `"S="` を含む 42 バイトの ASCII。`private` なので同一ファイル外からは読めない。
    private let ascii: [UInt8]

    /// 期待値の長さ。"S=" (2) + SHA-1 ダイジェスト 20 バイトの 16 進 40 桁。
    public static let byteCount = 42

    /// 自分で計算した期待値から作る（`MSCHAPv2.generateAuthenticatorResponse` の戻り値）。
    init(computed: String) {
        let bytes = Array(computed.utf8)
        precondition(bytes.count == Self.byteCount, "自分の計算が 42 バイトでない = 実装バグ")
        self.ascii = bytes
    }

    /// 受信したフィールドから作る。**形が違うものはここで落とす**（fail-closed）。
    /// 大文字 16 進以外は受け付けない（RFC 2759 §8.7 は大文字を規定しており、
    /// 小文字を許すと「大文字小文字を無視した比較」への滑り坂になる）。
    init(validatingReceived bytes: [UInt8]) throws(AuthFailure) {
        guard bytes.count == Self.byteCount else {
            throw .serverAuthenticatorMalformed(
                reason: "S= フィールドが \(bytes.count) バイト（期待 \(Self.byteCount)）")
        }
        guard bytes[0] == UInt8(ascii: "S"), bytes[1] == UInt8(ascii: "=") else {
            throw .serverAuthenticatorMalformed(reason: "S= で始まっていない")
        }
        for byte in bytes[2...] {
            let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
            let isUpperHex = byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F")
            guard isDigit || isUpperHex else {
                throw .serverAuthenticatorMalformed(reason: "S= の値が大文字 16 進でない")
            }
        }
        self.ascii = bytes
    }

    /// **唯一の比較経路。** 定数時間。
    public func matches(_ other: AuthenticatorResponse) -> Bool {
        ConstantTime.equals(ascii, other.ascii)
    }

    /// 診断用。値は出さない（一致/不一致だけが情報であり、値はサーバ側の秘密に依存する）。
    public func redactedDescription() -> String { "S=<40 hex>" }
}

extension UInt8 {
    fileprivate init(ascii scalar: Unicode.Scalar) {
        self = UInt8(scalar.value)
    }
}
