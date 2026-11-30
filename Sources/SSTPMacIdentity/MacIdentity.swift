// MacIdentity.swift — macOS アプリ（SSTP Client）の識別子。**ここが単一の正。**
//
// ★ 以前は SDK（sstp-sdk）の SSTPCore / SSTPKeychain に埋め込まれていた。SDK は製品の識別子を
//   持たない形にしたので、macOS アプリ・sstpcred が共有する値をこのモジュールへ移した。
//   型名（`TunnelBundle` / `AppGroup`）と拡張メンバの綴り（`KeychainScope.production` など）は
//   分離前と同じにしてある（呼び出し側と source pin をそのまま使うため）。
// ★ 値は**既に保存されている資格情報を見つけるための値**なので変えない。字面は
//   `MacIdentityPinTests` の golden が固定し、拡張の Info.plist（keychain の scope と root 専用
//   ファイルの候補）との一致も同じテストが見る。拡張は SDK として、自分の Info.plist から読む。

import SSTPCore
import SSTPKeychain

/// 拡張（sysex / appex 共通）の bundle ID の既定値。
/// アプリは通常 `Info.plist` の `SSTPTunnelBundleIdentifier` から読み、読めなかったときだけこの値へ倒す。
/// plist ⇔ `build-app.sh` の `TUNNEL_ID` の一致は `build-app.sh` の preflight が見る。
public enum TunnelBundle {
    /// sysex では実行ファイル名も同一文字列でなければならない。
    public static let identifier = "com.ratrun.sstpclient.tunnel"
}

/// アプリと拡張が共有する App Group（keychain の access group も同じ値）。
public enum AppGroup {
    public static let identifier = "2U5G544JTD.com.ratrun.sstpclient"
}

extension KeychainCredentialStore {
    /// 保存済み項目の `kSecAttrService`。
    public static let service = "com.ratrun.sstpclient.vpn"
}

extension KeychainScope {
    /// macOS アプリと appex が実際に使う scope。テストはこれを**一切使わない**。
    /// appex の Info.plist（`SSTPKeychainAccessGroup` / `SSTPKeychainService`）も同じ値を持つ。
    public static let production = KeychainScope(accessGroup: AppGroup.identifier,
                                                 service: KeychainCredentialStore.service)
}

extension CredentialFilePaths {
    /// root 専用ファイル案の候補ディレクトリ（書き手 = sstpcred）。順序は「拡張の sandbox が通しそうな順」。
    /// 読み手（sysex）は Info.plist の `SSTPRootCredentialDirectories` に同じ配列を持つ。
    ///
    /// 1. 拡張自身の group container（root 側）。実測で拡張の UserDefaults がここへ落ちる。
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
