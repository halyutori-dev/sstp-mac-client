// main.swift — 実行の入口。
//
// SwiftPM の executable target では `main.swift` に `@main` を置けないので、
// トップレベルコードから `SSTPClientApp.main()` を呼ぶ形にしている
// （リードがこのマシンで動作確認済みの形）。
//
// この入口を別に持つ理由はもう 1 つある: **GUI を立ち上げる前に検査だけして終われる。**
// `--verify-symbols` は 12 個の presentation の SF Symbols 名が実在するかを
// 実物の AppKit カタログに問い合わせ、表を印字して終了する。
// SSTPUI は AppKit を import しない（W4-1 の pin）ので、実在性の検査はここでしかできない。
// 存在しない symbol 名は例外にならず**無言で空白として描かれる** — メニューバーでは
// 「アイコンが出ない」= アプリが居ないのと区別できない、という壊れ方になる。

import Foundation

if CommandLine.arguments.contains("--verify-symbols") {
    exit(SymbolCatalogCheck.run() ? 0 : 1)
}

SSTPClientApp.main()
