// ProviderFailureClassification.swift — V3 WP-C: 拡張 → アプリの NSError の
// 安定した domain/code の表。
//
// ★ 691 の判定はここに無い。`SSTPSessionFailure.msChapError`（型）で運び、
//   拡張の `ProviderStartError.asNSError()` が `== 691` を見る。以前は 160 字で
//   切られる `reason` 文字列を検索していたため、前置きが長いと 691 を取りこぼした。
//
// ★ なぜここに置くか: 拡張（`SSTPTunnelKit` の `ProviderStartError.asNSError()`）と
//   アプリ（`SSTPApp` の `ProviderFailurePresentation`）の**両方**がこの表を読む。
//   別々に定数を持つと、片方だけ直したときに「拡張は 691 を送っているのに
//   アプリは別の数と比べる」黙った不一致になる。両者が既に依存している
//   SSTPCore に置けば、1 箇所を直せば両側が揃う。
//
// ★ code の rawValue は契約。一度出荷したら値を変えない
//   （`fetchLastDisconnectError` 経由でアプリが数値として照合する）。

import Foundation

/// 拡張が `startTunnel` の completionHandler / `cancelTunnelWithError` に渡す
/// NSError の code。
public enum ProviderFailureCode: Int, Sendable, Equatable, CaseIterable {
    /// MS-CHAPv2 の E=691（サーバがユーザー名またはパスワードを拒否した）。
    /// 691 という値そのものを code に使う（プロトコルのエラーコードと同じ数字
    /// にしておくと、unified log の `reason=` と画面の「コード 691」が一致する）。
    case authenticationRejected = 691
    case badConfiguration = 1
    case tls = 2
    /// 資格情報を（サーバへ問い合わせる前に）取得できなかった。
    case credentialUnavailable = 3
    /// 上記以外のセッション失敗（LCP/IPCP/echo、691 以外の認証失敗を含む）。
    case session = 4
    /// 一度も確立しなかった/確立後に相手が切断した。
    case peerDisconnected = 5
    /// 資格情報未設定の診断モード（ACK までで意図的に停止）。
    case diagnosticOnly = 6
}

public enum ProviderFailureDomain {
    /// 拡張が投げる NSError の domain。`PacketTunnelProvider` の unified log
    /// subsystem と同じ文字列（`Info.plist` の `NEProviderClasses` とは無関係）。
    public static let name = "com.ratrun.sstpclient.tunnel"
}
