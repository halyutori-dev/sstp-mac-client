// DevSwitches.swift — development-only UI launch switches.
//
// ★ なぜ起動引数を static に持たせるか（実測した危険、2026-08-30）:
//
//   以前は `main.swift` のトップレベルに `let arguments = CommandLine.arguments` を
//   置き、`MainWindowView` / `SSTPClientApp` / `SessionCoordinator` がその global を
//   直接参照していた。**main.swift のトップレベル変数は遅延初期化されない** —
//   実行ファイルの `main` が走るときに順番に初期化される。だから実行ファイルの
//   `main` を通らない文脈（テストホスト）ではゼロ初期化のまま読まれ、
//   **実際に中身へ触ると SIGSEGV になる**（実測: `unexpected signal code 11`）。
//
//   当時それでも落ちなかったのは、通常版の分岐が `#else` で `false` を返して
//   **配列に一度も触らなかった**という偶然のおかげにすぎない。probe 版では触るし、
//   通常版でも「引数を 1 つ読む」コードを足した瞬間に落ちる。しかも同じ変更で
//   `SSTPApp` を `SSTPUITests` の依存に足したので、踏む距離は 1 行だった。
//
//   ⇒ ここは**普通の static**（`swift_once` で遅延初期化される）なので、
//     どの文脈から読んでも安全。`main.swift` が起動時に一度だけ値を入れる。
//     `CommandLine.arguments` を読むのは今も `main.swift` だけ
//     （`ProbeSymbolPinTests` が単一読取と、その global を他ファイルが
//     参照していないことの両方を固定している）。

enum DevSwitches {

    /// 起動引数。`main.swift` が一度だけ入れる。入れる前は空
    /// （= 開発用スイッチはすべて off。テストホストでも安全に読める）。
    @MainActor private(set) static var launchArguments: [String] = []

    /// `main.swift` だけが呼ぶ。テストは既定値へ戻すためにも使う。
    @MainActor
    static func configure(launchArguments: [String]) {
        self.launchArguments = launchArguments
    }

    /// 検証用: 設定画面を開いた状態で起動する。
    @MainActor static var opensSettings: Bool { has("--ui-settings") }

    /// 検証用: 編集シートを資格情報から（パスワード欄に焦点を置いて）開く。
    @MainActor static var opensCredentialSheet: Bool { has("--ui-sheet-credential") }

    /// 検証用: 接続先シートを開いた状態で起動する。
    @MainActor static var opensProfileSheet: Bool {
        has("--ui-sheet") || has("--ui-sheet-credential")
    }

    /// ★ 通常版では**常に false**。開発用スイッチは probe ビルドだけの面であり、
    ///   製品の操作面を増やさない。`#if` を各プロパティに散らさず 1 箇所に集める。
    @MainActor
    private static func has(_ flag: String) -> Bool {
#if SSTP_PROBES
        launchArguments.contains(flag)
#else
        false
#endif
    }
}
