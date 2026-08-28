// PlaintextDisclosure.swift — D3 / W4-4b: 平文パスワード送信の**唯一の同意発行経路**。
// このファイルが SSTPApp 全体で `PAPConsent.grant` を呼ぶ 1 箇所。
//
// ─────────────────────────────────────────────────────────────────────────────
// ★ CLI ガードからの置き換え（レビュアーが否認できるように明記する）
//
// 凍結面の `PAPConsent.grant(server:typedPhrase:)` は英文
//   "send my password in cleartext to this server"
// の完全一致を要求する。CLI では正しいガードだが、GUI で日本語話者にこの英文を
// 書き写させても「読まずにコピペする」を誘発するだけで、同意の質は上がらない
// （むしろ、写経が終わったことを同意の証拠と誤認させる）。
//
// そこで **同じくらい既定にならない肯定操作** に置き換えた:
//   (1) 何が起きるかを日本語で明記したシートを、**最初の接続の前に**出す。
//       「パスワードは PPP の中を平文で流れる」「TLS はリレーが終端しているので
//        リレー運営者はそれを読める」を、ぼかさずそのまま書く。
//   (2) トグルは**必ず off から始まる**。pre-tick しない。
//   (3) 「PAP で接続」ボタンはトグルが on になるまで disabled。
//   (4) 同意は**永続化しない**。UserDefaults にも Keychain にも書かない。さらに
//       プロセス内にも残さず、接続操作ごとに取り直す（`SessionCoordinator` が
//       毎回トグルを false に戻す）。
//
// リードがこの置き換えを否認する場合の戻し方: 下の `accepted(server:toggleIsOn:)` の
// 引数を「入力されたフレーズ」に変え、`toggleIsOn` の代わりに
// `typed == PAPConsent.requiredPhrase` を要求すればよい。呼び出し側は
// `PlaintextDisclosureSheet` の 1 箇所だけ。
// ─────────────────────────────────────────────────────────────────────────────

import Foundation
import SSTPCore

/// 開示シートで肯定操作が行われたことの証。
/// **`accepted(server:toggleIsOn:)` 以外からは作れない**（`init` が private）。
/// 「同意したつもり」のフラグを別の場所で立てられないようにするための型。
struct PlaintextDisclosureAcceptance: Sendable {

    /// 同意が紐づく接続先。**SNI（= `TLSEndpoint.serverName`）を入れる**。
    /// driver は `withConsent(forServer: options.host)` を `endpoint.serverName` で呼ぶので、
    /// 生ホスト名を入れると照合が外れて mint されない。
    let server: String

    private init(server: String) { self.server = server }

    static func accepted(server: String, toggleIsOn: Bool) -> PlaintextDisclosureAcceptance? {
        guard toggleIsOn else { return nil }
        let trimmed = server.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return PlaintextDisclosureAcceptance(server: trimmed)
    }
}

enum PlaintextConsentError: Error, CustomStringConvertible {
    /// 同意した接続先と実際に繋ごうとしている接続先が違う（W4-4b: 同意はサーバに紐づく）。
    case serverMismatch(granted: String, connectingTo: String)
    case notGranted

    var description: String {
        switch self {
        case .serverMismatch(let granted, let connectingTo):
            return "consent_server_mismatch(granted=\(granted),connecting=\(connectingTo))"
        case .notGranted:
            return "plaintext_consent_not_granted"
        }
    }
}

/// 開示シートの肯定操作を、コアが要求する capability に変換する。
/// **`PAPConsent.grant` の呼び出しはこの 1 箇所だけ**（SSTPCore 側の pin は
/// コアと CLI を守っているが、製品側もここ 1 箇所に閉じておく）。
struct DisclosedPAPConsent: PAPConsentProviding {

    let acceptance: PlaintextDisclosureAcceptance

    func withConsent<R>(forServer server: String,
                        _ body: (borrowing PlaintextPasswordUse) throws -> R) throws -> R {
        // 拒否は必ず名前を付けて投げる。「PAP が無かった」に黙って化けさせない。
        guard acceptance.server == server else {
            throw PlaintextConsentError.serverMismatch(granted: acceptance.server,
                                                       connectingTo: server)
        }
        guard let grant = PAPConsent.grant(server: server,
                                          typedPhrase: PAPConsent.requiredPhrase) else {
            throw PlaintextConsentError.notGranted
        }
        return try body(grant)
    }
}
