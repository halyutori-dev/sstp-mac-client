// RandomSource.swift — W1-7b: peer challenge の乱数源を注入可能にする。
//
// なぜ seam を切るか: MS-CHAPv2 の Peer-Challenge が固定値だと、テストは通るのに
// **リレーに対して再生可能**になる（CONTEXT §4.1: リレーは TLS を終端しているので
// challenge/response をそのまま観測・再送できる）。「毎回違う」ことをテストで証明するには
// 本番の乱数源をそのまま使う必要があり、同時に RFC ベクタとのバイト一致を確かめるには
// 固定値を注げる必要がある。両方を満たす唯一の形が注入。
//
// `MSCHAPv2AuthTests.testNoRNGOrChallengeLiteralsOutsideTests` が
// 「`SecRandomCopyBytes` は Sources/ のこのファイルだけ」「他の RNG は Sources/ に無い」
// を機械的に強制する。

import Foundation
import Security

public protocol RandomSource: Sendable {
    /// 暗号論的乱数を `count` バイト返す。失敗は握り潰さず投げる。
    func randomBytes(_ count: Int) throws(AuthFailure) -> [UInt8]
}

/// 本番の乱数源。`SecRandomCopyBytes` は Sources/ の中でここにしか現れない。
public struct SecRandomSource: RandomSource {
    public init() {}

    public func randomBytes(_ count: Int) throws(AuthFailure) -> [UInt8] {
        precondition(count > 0)
        var out = [UInt8](repeating: 0, count: count)
        let status: Int32 = out.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        // fail-closed: 乱数が取れなかったら弱い値で続行せず中断する。
        guard status == errSecSuccess else { throw .randomSourceFailed(status: status) }
        return out
    }
}
