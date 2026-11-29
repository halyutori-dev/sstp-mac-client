// AppPackaging.swift — このアプリが**どの形で包まれているか**（計画 A §2.3）。
//
// ★ なぜアプリが自分の形を知る必要があるか:
//
//   同じ `SSTPApp` の実行ファイルが 2 通りの .app に入る。
//     * sysex 版（Developer ID 配布）— `Contents/Library/SystemExtensions/*.systemextension`。
//       拡張は **root** で動くので、アプリが利用者のキーチェーン領域に保存した項目は
//       解決できない（旧方式のファイル型 login キーチェーンで F7 = −25300 実測）。
//       資格情報は root 専用ファイル（rootFile lane）から読む。
//     * appex 版（App Store 配布）— `Contents/PlugIns/*.appex`。拡張は**利用者権限**で
//       動くので、アプリが Data Protection キーチェーンに保存した項目を永続参照で解決できる
//       （keychainReference lane）。導入 UI は無い（pluginkit が面倒を見る）。
//
//   形が違うと「選べる lane」も「システム拡張の導入 UI を出すか」も変わる。
//   ビルド時に決まる事実なので、`build-app.sh` が app の `Info.plist` へ
//   `SSTPPackaging` を書き込み、アプリはそれを読む。
//
// ★ 無い・型違い・未知の値は **sysex**（= 現行の挙動）へ倒す。
//   これは fail-closed 側でもある: 未知の値を appex に倒すと、sysex 版で
//   システム拡張の導入 UI が消え、**利用者は拡張を有効化できなくなる**
//   （画面から入口が無くなるので、原因も分からない）。
//
// ★ lane の選択肢をここが決める（WP1 の self-audit 指摘 P1 への対処）:
//   `CredentialStrategy.availableCases` は「resolve が明示扱いする値」の集合で、
//   「この配布形態で選んでよい値」ではない。両者を同じ集合にすると、sysex 版の
//   設定画面から未配線の keychainReference を選んで永続化でき、**接続できないのに
//   保存できてしまう**詰みが作れる。だから選択肢は配布形態で絞り、保存も拒否する。

import Foundation
import SSTPCore

enum AppPackaging: String, Sendable, CaseIterable {

    /// 現行 v22 の形。システム拡張（root）。
    case sysex

    /// App Store 配布の形。アプリ拡張（利用者権限）。
    case appex

    /// `build-app.sh` が app の Info.plist へ書くキー。
    static let infoPlistKey = "SSTPPackaging"

    /// このビルドの形。`Info.plist` に無い・壊れている → sysex。
    static var current: AppPackaging {
        read(from: Bundle.main.object(forInfoDictionaryKey: infoPlistKey))
    }

    /// `Info.plist` の値の解釈を 1 箇所に集める（`current` は測れないが、これは測れる）。
    static func read(from value: Any?) -> AppPackaging {
        guard let raw = value as? String,
              let parsed = AppPackaging(
                rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return .sysex }
        return parsed
    }

    // MARK: - 資格情報の経路

    /// この配布形態で**選んでよい** lane。空にしてはならない（設定画面が
    /// 何も選べず、保存を拒否し続ける理由も画面に出ない状態になる）。
    static func selectableStrategies(for packaging: AppPackaging) -> [CredentialStrategy] {
        switch packaging {
        case .sysex: return [.rootFile]
        case .appex: return [.keychainReference]
        }
    }

    var selectableStrategies: [CredentialStrategy] { Self.selectableStrategies(for: self) }

    /// 保存済みの選択が無いときの既定。**選択肢の先頭**にする — 選択肢と別に
    /// 決めると、片方だけ変えたときに「既定が選べない値」になる。
    static func defaultStrategy(for packaging: AppPackaging) -> CredentialStrategy {
        selectableStrategies(for: packaging).first ?? CredentialStrategy.fallbackForUnknownValue
    }

    // MARK: - システム拡張

    /// このビルドが**自分でシステム拡張を導入するか**。
    /// appex 版には導入すべきシステム拡張が存在しないので、導入 UI も
    /// 起動時の問い合わせも持たない（問い合わせれば必ず「未インストール」になり、
    /// 画面が実態と食い違う = 嘘になる）。
    static var managesSystemExtension: Bool { current == .sysex }
}

extension SystemExtensionInstaller {

    /// 実インストール状態の問い合わせ。**配布形態のゲートを通る唯一の入口**。
    ///
    /// ★ 呼び出し側が `refreshInstalledState()` を直接呼ばないこと自体を
    ///   `CredentialLaneUIPinTests` が固定している（ゲートを通らない呼び出しが
    ///   増えると、appex 版が「未インストール」と表示し続ける）。
    func refreshInstalledStateIfManaged() {
        guard AppPackaging.managesSystemExtension else { return }
        refreshInstalledState()
    }
}
