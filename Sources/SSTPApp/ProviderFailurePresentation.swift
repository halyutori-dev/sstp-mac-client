// ProviderFailurePresentation.swift — V3 WP-C: `TunnelController` が
// `fetchLastDisconnectError` から受け取る NSError を画面文言へ写す純粋関数。
//
// ★ なぜ userInfo を一切読まないのか: 拡張（`SSTPTunnelKit`）は
//   `NSLocalizedDescriptionKey` に自分の定型文を入れて渡してくるが、この関数は
//   その文字列を**信用しない**。domain と code（両方 SSTPCore の
//   `ProviderFailureCode` / `ProviderFailureDomain` — 拡張とアプリの共有契約）
//   だけを見て、こちら側の固定テーブルから文言を作る。二重に固定することで、
//   拡張側の実装が将来何を userInfo に詰めても（悪意・バグ・合成の username を
//   含めても）画面には現れない。

import Foundation
import SSTPCore
import SSTPMacIdentity

enum ProviderFailurePresentation {

    /// `error` から分類 code を取り出す。自 domain を直接見て、無ければ
    /// `NSUnderlyingErrorKey` の自 domain を見る（NE がエラーを包む場合に備える）。
    /// 未知の code / 無関係な domain は nil。
    static func code(for error: NSError) -> ProviderFailureCode? {
        if let own = ownCode(error) { return own }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return ownCode(underlying)
        }
        return nil
    }

    /// 画面に出してよい定型文。`code(for:)` が nil を返す場合は nil
    /// （呼び出し側は従来の「理由を受け取れませんでした」を出す）。
    static func text(for error: NSError) -> String? {
        code(for: error).map(text(forCode:))
    }

    private static func ownCode(_ error: NSError) -> ProviderFailureCode? {
        guard error.domain == ProviderFailureDomain.name(providerBundleIdentifier: TunnelBundle.identifier) else { return nil }
        return ProviderFailureCode(rawValue: error.code)
    }

    /// code だけから決まる固定文。**userInfo の値をここへ渡す経路が無い**
    /// （関数の引数が `ProviderFailureCode` だけなので、混ぜようとしてもコンパイルできない）。
    private static func text(forCode code: ProviderFailureCode) -> String {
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
