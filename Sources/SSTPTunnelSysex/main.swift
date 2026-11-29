// main.swift — システム拡張プロセスの入口。
//
// NE のシステム拡張は `NEProvider.startSystemExtensionMode()` で NE 側に制御を渡し、
// そのあとプロセスは走り続けなければならない（ここで抜けると拡張は即死する）。
// SwiftPM の `main.swift` はトップレベルコードなので @main は使えない。
//
// ★ provider 本体は `SSTPTunnelKit`（`Sources/SSTPTunnel/`）に居る。このファイルは
//   sysex 用の入口 1 本だけを持つ executableTarget で、appex 側の入口
//   （`Sources/SSTPTunnelAppex/Entry.swift`）と対になる（計画 A §2.1）。
//   `_ = PacketTunnelProvider.self` は**リンクの錨**である: OS は provider を
//   Info.plist の `NEProviderClasses` 文字列から ObjC ランタイム越しに探すので、
//   Swift の呼び出し元が居ないとリンカがクラスを落としうる。落ちても
//   コンパイルは通り、実機で「拡張が起動しない」形で壊れる。
//   `scripts/build-app.sh` は `nm` で `_OBJC_CLASS_$_SSTPPacketTunnelProvider` の
//   実在をビルド時に確認する。

import Foundation
import NetworkExtension
import SSTPTunnelKit

_ = PacketTunnelProvider.self

autoreleasepool {
    NEProvider.startSystemExtensionMode()
}

// NE がプロバイダを呼び出すまで待つ。**これが無いと即 exit する。**
dispatchMain()
