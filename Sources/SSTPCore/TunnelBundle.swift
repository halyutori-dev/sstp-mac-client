// TunnelBundle.swift — 拡張（sysex / appex 共通）の bundle ID の**既定値**を 1 箇所に置く。
//
// ★ アプリは通常 `Info.plist` の `SSTPTunnelBundleIdentifier` から拡張の ID を読み、
//   読めなかったときだけこの値へ倒す。以前は `?? "com.ratrun.sstpclient.tunnel"` が
//   4 箇所（TunnelController / SystemExtensionInstaller / 2 つの probe）に別々に書かれ、
//   `build-app.sh` の `TUNNEL_ID` とも比較されていなかった。
//   plist ⇔ `TUNNEL_ID` の一致は `build-app.sh` の preflight が、
//   この字面が `Sources` 内で増えないことは `ProviderClassNamePinTests` が見る。

public enum TunnelBundle {

    /// 拡張の bundle ID。sysex では実行ファイル名も同一文字列でなければならない。
    public static let identifier = "com.ratrun.sstpclient.tunnel"
}
