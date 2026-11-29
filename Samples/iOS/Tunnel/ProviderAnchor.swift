// ProviderAnchor.swift — この拡張のソースはこれだけ（SDK 計画 §6.2）。
//
// SDK の provider（`SSTPPacketTunnelProvider`）を**継承せずに**そのまま使う。OS は Info.plist の
// `NSExtensionPrincipalClass` の文字列で ObjC ランタイムからクラスを探すので、Swift 側からの
// 参照が無いとリンカが静的ライブラリのオブジェクトを落としうる。下の参照がリンクの錨。
// keychain の access group と service は、この拡張の Info.plist から provider が読む。

import SSTPTunnelKit

let sstpProviderAnchor: AnyClass = PacketTunnelProvider.self
