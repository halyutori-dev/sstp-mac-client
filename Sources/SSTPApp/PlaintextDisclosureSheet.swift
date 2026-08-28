// PlaintextDisclosureSheet.swift — 平文パスワード送信の開示画面。
//
// 設計上の約束（`PlaintextDisclosure.swift` のヘッダに理由を書いてある）:
//   * トグルは**必ず off から始まる**。`toggleIsOn` は呼び出し側が毎回 false に戻す。
//   * 「PAP で接続」は toggle が on になるまで disabled。
//   * 既定のフォーカス・既定のボタンを「接続」に置かない（Enter で通り抜けない）。
//   * ここに書いてある事実は**ぼかさない**。「安全でない可能性があります」ではなく
//     「リレー運営者はパスワードを読めます」と書く。

import SSTPCore
import SwiftUI

struct PlaintextDisclosureSheet: View {

    let serverName: String
    let username: String
    @Binding var toggleIsOn: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("パスワードが平文で送られます")
                        .font(.title3).bold()
                    Text("接続先: \(serverName) / ユーザー: \(username)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                bullet("この接続先は PAP しか受け付けません。PAP はパスワードを"
                       + "**暗号化せずそのまま** PPP の中に載せます。")
                bullet("TLS はこの Mac とサーバの間で終端しています。"
                       + "VPN Azure のリレーを経由する場合、**リレーの運営者は"
                       + "復号された通信を見られる立場にいます**。"
                       + "つまり運営者はあなたのパスワードを読めます。")
                bullet("したがってこのパスワードは「第三者に渡ったもの」として扱ってください。"
                       + "接続後はローテーション（変更）することを前提にしてください。")
                bullet("同意はこの 1 回の接続にだけ使われます。保存しません。"
                       + "次に接続するときはまたこの画面が出ます。")
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: $toggleIsOn) {
                Text("上記を理解しました。このサーバにパスワードを平文で送ることに同意します。")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)

            Divider()

            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("PAP で接続") { onConfirm() }
                    .buttonStyle(.borderedProminent)
                    // ★ 既定アクションにしない。Enter の連打で同意が通らないようにする。
                    .disabled(!toggleIsOn)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("・")
            Text(Self.markdown(text)).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// `**強調**` を活かす。パースできなければ素の文字列に落とす
    /// （開示の本文が消えるのは最悪なので、ここは必ず何か出す）。
    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }
}
