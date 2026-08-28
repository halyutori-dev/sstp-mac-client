// main.swift — システム拡張プロセスの入口。
//
// NE のシステム拡張は `NEProvider.startSystemExtensionMode()` で NE 側に制御を渡し、
// そのあとプロセスは走り続けなければならない（ここで抜けると拡張は即死する）。
// SwiftPM の `main.swift` はトップレベルコードなので @main は使えない。

import Foundation
import NetworkExtension

autoreleasepool {
    NEProvider.startSystemExtensionMode()
}

// NE がプロバイダを呼び出すまで待つ。**これが無いと即 exit する。**
dispatchMain()
