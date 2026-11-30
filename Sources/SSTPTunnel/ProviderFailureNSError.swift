// ProviderFailureNSError.swift — V3 WP-C: `ProviderStartError` を、拡張が
// `startTunnel` の completionHandler / `cancelTunnelWithError` へ渡す NSError へ写す。
//
// ★ なぜ NSError を自分で組むのか: `Error` を Objective-C ブリッジに任せると
//   domain がその Swift 型のマングルされた名前になり、code がケースの並び順に
//   なる — どちらも**再コンパイルで動きうる**ので、アプリ側が数値で照合する
//   契約にならない。`ProviderFailureCode`（SSTPCore）の rawValue を明示的に
//   code へ入れることで、domain/code を安定させる。
//
// ★ `NSLocalizedDescriptionKey` は**必ず固定テーブル（`localizedDescription(for:)`）
//   からだけ**作る。`ProviderStartError` の associated value（構成の詳細文字列や
//   `SSTPSessionFailure` の reason など）を絶対に埋め込まない —
//   それらには host・接続先の識別子・診断文字列が入りうるので、"定型文" という
//   要件を満たすにはコードが物理的にアクセスできない形にするのが最も強い。
//   `ProviderFailureNSErrorTests.testTheNSErrorBuilderNeverInterpolatesHostUsernameOrSecret`
//   がこの構造をソース走査で固定する。

import Foundation
import SSTPCore

extension ProviderStartError {

    /// 安定した domain/code を持つ NSError へ写す。
    func asNSError() -> NSError {
        var userInfo: [String: Any] = [:]
        let code: ProviderFailureCode
        switch self {
        case .badConfiguration:
            code = .badConfiguration
        case .tls:
            code = .tls
        case .session(_, let msChapError, let stage):
            // `PacketTunnelProvider.runSession` は `SSTPSessionFailure.msChapError` を
            // ここへ運ぶ。691（MS-CHAPv2 の認証拒否）だけを専用 code に上げる。
            // ★ 診断文字列（160 字で切られる）は見ない。691 以外・番号なしは汎用 code（fail-closed）。
            code = msChapError == 691 ? .authenticationRejected : .session
            // ★ 実機で「どこで止まったか」をアプリが示せるよう、段の名前（固定の列挙値）と
            //   MS-CHAPv2 の番号だけを載せる。診断文字列は載せない（host 等が入りうる）。
            if let stage { userInfo["stage"] = stage.rawValue }
            if let msChapError { userInfo["msChapError"] = msChapError }
        case .credentialUnavailable(let lane, let detail):
            code = .credentialUnavailable
            // lane/detail は `CredentialStrategy.rawValue` や
            // `KeychainCredentialError` の **case 名**だけ（値・username は無い）。
            userInfo["lane"] = lane
            userInfo["detail"] = detail
        case .sessionEnded:
            code = .peerDisconnected
        case .diagnosticOnly:
            code = .diagnosticOnly
        }
        userInfo[NSLocalizedDescriptionKey] = Self.localizedDescription(for: code)
        return NSError(domain: ProviderFailureDomain.name, code: code.rawValue, userInfo: userInfo)
    }

    /// code だけから決まる固定文。**関数の引数に元の文字列を渡さない** —
    /// この関数の型シグネチャそのものが「秘密・username・host を混ぜられない」
    /// ことを強制する。
    private static func localizedDescription(for code: ProviderFailureCode) -> String {
        switch code {
        case .authenticationRejected:
            return "認証が拒否されました（サーバーがユーザーIDまたはパスワードを受け付けませんでした。コード 691）。"
                + "接続先を編集してパスワードを再入力してください。"
        case .badConfiguration:
            return "接続設定が不正です。接続先の設定を確認してください。"
        case .tls:
            return "サーバに安全に接続できませんでした。"
        case .credentialUnavailable:
            return "保存されている資格情報を取得できませんでした。"
        case .session:
            return "接続に失敗しました。詳しい理由は拡張のログにあります。"
        case .peerDisconnected:
            return "接続先が切断しました。"
        case .diagnosticOnly:
            return "資格情報が設定されていないため、接続の確認だけで停止しました。"
        }
    }
}

extension ProviderStartError {
    /// 自動再接続の判断に使う失敗の種類（`TunnelReconnectPlanner`）。
    /// CHAP の Failure（番号付き）と認証の段の失敗は認証拒否として扱い、同じ資格情報で繰り返さない
    /// （アカウントのロックを避ける）。他のセッション失敗・TLS・相手の切断は待てば直りうるものとする。
    var reconnectKind: TunnelReconnectPlanner.FailureKind {
        switch self {
        case .session(_, let msChapError, let stage):
            return (msChapError != nil || stage == .auth) ? .authenticationRejected : .transient
        case .tls, .sessionEnded:
            return .transient
        case .credentialUnavailable:
            return .credentialUnavailable
        case .badConfiguration, .diagnosticOnly:
            return .configuration
        }
    }
}
