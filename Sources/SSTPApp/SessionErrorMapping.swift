// SessionErrorMapping.swift — `SSTPSessionFailure` を凍結面の `TunnelUIError` へ写す。
//
// 規律:
//   * **`reason` をそのままメッセージにしない。** `TunnelUIError.message` は既に
//     日本語の一文になっていて、`detail` は括弧の中に入る短い語である前提で書かれている。
//     生の reason（`transport_closed:TLSTransportError.closed(...)` のような文字列）を
//     丸ごと出すと、文の中に英語のスタックが混ざって「何をすればよいか」が消える。
//   * 分類できないものは推測せず `.unexpected(detail:)` に落とす（fail-closed）。
//     「たぶんネットワーク」で `.offline` を返すと、ユーザーは間違った場所を直す。
//   * トークン照合は best-effort であることを認めた上で、既定は最も無害な側
//     （`.cannotReachServer` = ホスト名とポートを確認、という助言）に寄せる。

import Foundation
import SSTPCore
import SSTPUI

enum SessionErrorMapping {

    /// `reason` から UI に出してよい短いトークンだけを取る。
    /// `a:b:c` 形式の左端（分類名）を使い、長さで丸める。
    static func token(_ raw: String, limit: Int = 48) -> String {
        let sanitized = SSTPLadder.sanitize(raw)
        let head = sanitized.split(separator: ":", maxSplits: 1).first.map(String.init) ?? sanitized
        let trimmed = head.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "詳細不明" }
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
    }

    static func map(_ failure: SSTPSessionFailure) -> TunnelUIError {
        let reason = failure.reason
        switch failure.stage {
        case .tls:
            if looksLikeTrustFailure(reason) { return .cannotVerifyServer }
            if looksLikeOffline(reason) { return .offline }
            return .cannotReachServer(detail: token(reason))
        case .http:
            // TLS は張れたのに SSTP セッションが開かない = サーバ側で SSTP が無効、
            // または別のものが 443 を持っている。
            return .serverAcceptedButNoSession
        case .ack:
            if reason.hasPrefix("call_connect_nak") {
                return .serverRefused(detail: token(reason))
            }
            return .serverAcceptedButNoSession
        case .lcp:
            return .negotiationFailed(stage: "LCP")
        case .auth:
            return authError(reason)
        case .ipcp:
            return .negotiationFailed(stage: "IPCP")
        case .callConnected:
            return .negotiationFailed(stage: "CALL_CONNECTED")
        case .echo:
            // 確立済みセッションが落ちた。契約に「セッションが切れた」専用の case は
            // 無い（`.reconnectGaveUp` は再接続を試みた後の話なので嘘になる）ので、
            // 文言が実際に合う `.unexpected`（= 予期しない停止）に写す。
            return .unexpected(detail: token(reason))
        case .deadline:
            // reason は `attempt_exceeded_<duration>_at_stage_<stage>`。
            return .negotiationFailed(stage: "期限切れ \(stageSuffix(of: reason))")
        }
    }

    /// 資格情報を解決できなかった（Keychain に無い / 未入力 など）。
    /// サーバとは一切通信していない段なので、サーバ由来のエラーに写してはならない。
    static func credentialResolutionFailure(_ error: any Error) -> TunnelUIError {
        if let credential = error as? AppCredentialError {
            return .unexpected(detail: credential.localizedJapanese)
        }
        return .unexpected(detail: token("\(error)"))
    }

    /// `TLSEndpoint` の構築失敗（SNI 未指定・ポート不正）。ホスト名とポートを
    /// 確認せよという助言がそのまま正しいので `.cannotReachServer` に写す。
    static func endpointFailure(_ error: any Error) -> TunnelUIError {
        .cannotReachServer(detail: token("\(error)"))
    }

    // MARK: - 認証段

    private static func authError(_ reason: String) -> TunnelUIError {
        // 実測: この live サーバは PAP しか提供しない。MS-CHAPv2 を要求すると
        // driver が自動ダウングレードを拒否してここに来る（D3）。契約にこの
        // ケース専用の文言があるのでそれを使う。
        if reason.contains("peer_requires_pap_but_mschapv2_was_requested") {
            return .serverWantsWeakerAuth(method: "PAP")
        }
        if reason.contains("peer_settled_on_mschapv2_but_pap_was_requested") {
            return .negotiationFailed(stage: "認証方式")
        }
        if reason.contains("badCredentials") { return .credentialsRejected }
        if reason.contains("passwordExpired") {
            return .accountRejected(detail: "パスワードの有効期限切れ")
        }
        if reason.contains("serverReportedError") {
            return .accountRejected(detail: token(reason))
        }
        // サーバ Authenticator Response の不一致 = リレーのなりすまし可能性。
        // 証明書検証の失敗と同じ重さで扱う（W1-7b）。
        if reason.contains("serverAuthenticator") { return .cannotVerifyServer }
        if reason.contains("consent") {
            return .unexpected(detail: "平文送信の同意がありません")
        }
        if reason.contains("no_credential_supplied") || reason.contains("credentialUnavailable") {
            return .unexpected(detail: "資格情報が設定されていません")
        }
        if reason.contains("peer_offered_no_auth_protocol") {
            return .negotiationFailed(stage: "認証方式の提示なし")
        }
        return .unexpected(detail: token(reason))
    }

    // MARK: - TLS 段のトークン照合（best-effort。既定は最も無害な側）

    /// 証明書 / 信頼評価の失敗。値は `NWError` の説明文から来るので、
    /// Secure Transport のエラーコードと語で見る。
    private static func looksLikeTrustFailure(_ reason: String) -> Bool {
        let markers = ["-9807", "-9808", "-9813", "-9814", "-9843", "-9824",
                       "certificate", "Certificate", "badCert", "TrustEvaluation",
                       "SSLPeerCert", "invalidCertificate"]
        return markers.contains { reason.contains($0) }
    }

    /// 端末側がオフライン。`NWError` の POSIX / DNS 表現で見る。
    /// **判定できないときは false**（`.offline` を誤って出すと直す場所を間違わせる）。
    private static func looksLikeOffline(_ reason: String) -> Bool {
        let markers = ["Network is down", "Network is unreachable",
                       "No route to host", "nw_path_unsatisfied",
                       "kDNSServiceErr_NoSuchRecord", "-65554", "-65563"]
        return markers.contains { reason.contains($0) }
    }

    /// `attempt_exceeded_..._at_stage_<stage>` の末尾の段名。取れなければ空文字。
    private static func stageSuffix(of reason: String) -> String {
        guard let marker = reason.range(of: "at_stage_") else { return "" }
        let tail = reason[marker.upperBound...]
        return tail.isEmpty ? "" : "(\(tail))"
    }
}
