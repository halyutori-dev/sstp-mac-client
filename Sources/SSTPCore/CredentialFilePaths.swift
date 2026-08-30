// CredentialFilePaths.swift — root 専用ファイルで資格情報を持つ案（案 A）の候補パス。
//
// ★ なぜ「候補」なのか（推測で決めてはいけない理由）:
//
//   システム拡張は root で動くが **sandbox の中に居る**。実測で確定している境界:
//     * 拡張自身の `UserDefaults(suiteName:)` の実体は
//       `/var/root/Library/Group Containers/<group>/…` になる（docs/gui.md 潰れた経路 3）
//     * root であっても**利用者の** group container へ書くと EPERM
//       （docs/gui.md 潰れた経路 4）— POSIX ではなく sysex の sandbox が止めている
//   ⇒ 「root なら任意のパスを読める」は成り立たない。**どのパスなら読めるかは
//     実測でしか決まらない。**
//
//   この一覧は「書き手（root の sstpcred）」と「読み手（root の拡張）」の
//   **単一の正**である。両者が別々にパスを持つと、書いた場所と読む場所が
//   食い違って「資格情報が無い」に見える壊れ方をする。
//
// ★ この案を採るかどうかも未確定である。詳細は docs/security-measurements.md の
//   「代替案」を参照。ここは測定の足場であり、採用の宣言ではない。

import Foundation

/// アプリと拡張が共有する App Group。**ここが単一の正。**
///
/// 以前は `SSTPApp.ProfileStoreObject.appGroup` にだけ在り、拡張側は
/// Info.plist の `NEMachServiceName` を通じて同じ文字列を持っていた。
/// 3 箇所に散った文字列はドリフトするので、値の宣言をここへ寄せた。
public enum AppGroup {
    public static let identifier = "2U5G544JTD.com.ratrun.sstpclient"
}

/// root 専用ファイル案の候補パス。
public enum CredentialFilePaths {

    /// 測定用マーカーのファイル名。**本番の資格情報とは別名**にして、
    /// 測定が本番の値を上書きしないようにする。
    public static let probeFileName = "credential-path-probe.bin"

    /// 本番で使うファイル名（案 A を採る場合）。
    public static let credentialFileName = "credential.bin"

    /// 候補ディレクトリ。順序は「拡張の sandbox が通しそうな順」。
    ///
    /// 1. 拡張自身の group container（root 側）。実測で拡張の UserDefaults が
    ///    ここへ落ちるので、sandbox が通す可能性が最も高い。
    /// 2. 管理者が置く一般的な場所。sandbox が通すかは未確定。
    /// 3. デーモン向けの場所。親ディレクトリを root 専用にできる。
    public static let candidateDirectories: [String] = [
        "/var/root/Library/Group Containers/\(AppGroup.identifier)",
        "/Library/Application Support/com.ratrun.sstpclient",
        "/var/db/com.ratrun.sstpclient",
    ]

    /// 測定用マーカーの絶対パス一覧。
    public static var probePaths: [String] {
        candidateDirectories.map { "\($0)/\(probeFileName)" }
    }
}
