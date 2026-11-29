// Entry.swift — アプリ拡張（appex）プロセスの入口（計画 A §2.1 / F5）。
//
// ★ 実際のエントリポイントは **リンカの `-e _NSExtensionMain`** である
//   （`Package.swift` の `SSTPTunnelAppex` の linkerSettings）。
//   appex は pluginkit が起動し、`NSExtensionMain` が Info.plist の
//   `NSExtension.NSExtensionPrincipalClass`（= `SSTPPacketTunnelProvider`）を
//   ObjC ランタイムから引いて provider を作る。だから Swift 側の `main` は
//   **呼ばれない**。
//
// ★ それでも `@main` を置く理由: SwiftPM の `executableTarget` は入口を要求する。
//   `main.swift` という名前にするとトップレベルコードになり `@main` が使えないので、
//   ファイル名は `Entry.swift` にしてある。
//
// ★ `_ = PacketTunnelProvider.self` は**リンクの錨**である。ObjC ランタイム越しの
//   間接参照しかないと、リンカが provider のオブジェクトファイルを落としうる。
//   落ちてもコンパイルは通り、実機で「拡張が起動しない」形でしか分からない。
//   `scripts/build-app.sh` は `nm` で
//   `_OBJC_CLASS_$_SSTPPacketTunnelProvider` の実在をビルド時に確認する（U3）。

import SSTPTunnelKit

@main
struct AppexEntry {
    static func main() {
        _ = PacketTunnelProvider.self
    }
}
