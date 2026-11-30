// CredentialStrategyStore.swift — 資格情報の経路の選択を永続化する。
//
// ★ なぜ App Group のファイルに置くか:
//   `UserDefaults` はこのサンドボックス下で**跨プロセスに残らない**ことが実測済み
//   （ProfileStoreObject の冒頭を参照。書き込みは例外を出さず、同一プロセス内では
//   読めるので気づけない）。同じ罠を踏まないよう、プロファイルと同じ
//   「App Group コンテナ内のファイル + 読み戻し確認」の形にする。
//
// ★ v22 の production lane は `rootFile` だけ。M1 の実測で `systemKeychain` はこの Mac
//   の全 OS ユーザーから読め、実機で `appSupplied` の provider-message も届かなかった。
//   保存済みの両 legacy 値は起動時に 1 回（`migrateLegacyIfNeeded`）packaging の既定へ
//   明示移行する。
//
// ★ 計画 C C16（S13）: 読み書きは `ProfileStorage`（`GroupContainerFileStorage`）を通す。
//   プロファイル・ジャーナルと同じ実装を使い、独自の URL 解決を持たない。`current` と
//   `save` は `read()` の 3 値で「無い」（初回）と「読めない」を区別する（`try?` で
//   潰さない）。

import Foundation
import os
import SSTPCore
import SSTPMacIdentity

@MainActor
enum CredentialStrategyStore {

    nonisolated static let fileName = "credential-strategy.v1.txt"

    /// 既定。**配布形態が決める**（§2.3）。sysex → rootFile、appex → keychainReference。
    ///
    /// ★ `CredentialStrategy.fallbackForUnknownValue`（= rootFile）をそのまま既定に
    ///   すると、appex 版が「root 専用ファイルを読む lane」で起動する。appex は
    ///   利用者権限なのでそのファイルを読めず、接続は必ず失敗する。
    ///   逆に無条件で keychainReference にすると sysex 版が壊れる（F7）。
    ///   ⇒ 形ごとに 1 つだけの選択肢を既定にする。
    nonisolated static var fallback: CredentialStrategy {
        AppPackaging.defaultStrategy(for: AppPackaging.current)
    }

    /// 本番の保存先。**呼ぶたびに作る**（テストは必ず `storage:` へ注入するので、
    /// 既定を参照しない限りコンテナを解決しない）。
    private static func defaultStorage() -> GroupContainerFileStorage {
        GroupContainerFileStorage(fileName: fileName)
    }

    nonisolated private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? AppGroup.identifier,
        category: String(describing: CredentialStrategyStore.self))

    /// 実際の保存先（診断で見たいので公開する）。
    ///
    /// ★ 診断の表示専用。読み書きは必ず `ProfileStorage` を通す（計画 C C16）。
    nonisolated static var path: String {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppGroup.identifier)?
            .appendingPathComponent(fileName).path ?? "(コンテナが取れない)"
    }

    /// いまの選択。無い・読めない・壊れている・未知の値なら packaging の既定。
    /// **読むだけ**（legacy 値の書き戻しは起動時の `migrateLegacyIfNeeded` が 1 回行う）。
    static var current: CredentialStrategy { current(packaging: AppPackaging.current) }

    /// `packaging` を注入できる形。`AppPackaging.current` は `Bundle.main` を読むので
    /// `swift test` からは動かせない。既定の切り替えを測れるようにここで受け取る。
    ///
    /// - Parameters:
    ///   - storage: 保存先。nil なら本番（App Group コンテナ）。テストは必ず渡す。
    ///   - unreadable: 「読めない」ときに理由（case 名だけ。パスを含めない）を受け取る口。
    ///     既定はログへ 1 行残す。「無い」（初回）では呼ばない。
    static func current(packaging: AppPackaging,
                        storage: ProfileStorage? = nil,
                        unreadable: (String) -> Void = { reason in
                            CredentialStrategyStore.logFallback(reason: reason)
                        }) -> CredentialStrategy {
        let fallback = AppPackaging.defaultStrategy(for: packaging)
        let data: Data?
        do {
            data = try (storage ?? defaultStorage()).read()
        } catch {
            unreadable(ErrorDiagnostics.errorCaseName(error))
            return fallback
        }
        guard let data else { return resolveCurrent(storedRawValue: nil, packaging: packaging) }
        // ★ UTF-8 として読めないバイト列は「壊れている」— 従来どおり既定へ倒す
        //   （`resolveCurrent` が非明示として扱う）。
        return resolveCurrent(storedRawValue: String(data: data, encoding: .utf8) ?? "",
                              packaging: packaging)
    }

    /// 「読めないので既定へ倒した」を 1 行残す（`current` の既定の `unreadable`）。
    nonisolated private static func logFallback(reason: String) {
        logger.error("経路の設定を読めないため、配布形態の既定を使います: \(reason, privacy: .public)")
    }

    /// 起動時に 1 回だけ呼ぶ（`SSTPClientApp.init`）。保存済みの legacy lane
    /// （`systemKeychain` / `appSupplied`）を packaging の既定へ書き戻す。
    ///
    /// ★ 以前は `current` が参照のたびに書き戻していた。`current` は画面の初期化・
    ///   接続ごとに呼ばれるので、読むだけの口が書き込みを起こしていた。
    /// ★ 書き戻しは best-effort。失敗しても `current` は legacy 値を非明示として
    ///   packaging の既定へ倒すので、繋がらない lane を選ぶことはない。読めないときは
    ///   何もしない（理由は次の `current` が残す）。
    static func migrateLegacyIfNeeded(packaging: AppPackaging = AppPackaging.current,
                                      storage: ProfileStorage? = nil) {
        let storage = storage ?? defaultStorage()
        guard let data = try? storage.read(),
              let raw = String(data: data, encoding: .utf8) else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == CredentialStrategy.systemKeychain.rawValue
            || trimmed == CredentialStrategy.appSupplied.rawValue else { return }
        // ★ 書き戻し先は固定の rootFile ではなく、この packaging の既定
        //   （sysex → rootFile、appex → keychainReference）。appex 版に
        //   legacy 値が残っていた場合、rootFile へ固定で書き戻すと
        //   appex では絶対に繋がらない lane へ「移行」してしまう
        //   （self-audit 指摘）。
        storage.write(Data((AppPackaging.defaultStrategy(for: packaging).rawValue + "\n").utf8))
    }

    /// I/O を持たない純粋な判定。`current(packaging:)` が読んだ生の保存値
    /// （無ければ nil）と packaging から、採用する lane を返す。
    ///
    /// ★ fail-closed（WP3 で追加。WP2 の抜け穴）: 保存済みの値が
    ///   `AppPackaging.selectableStrategies(for: packaging)` に**含まれない**ときは
    ///   保存値を採用せず既定へ倒す。`CredentialStrategy.resolve` の
    ///   `wasExplicit` だけでは「resolve が明示扱いする値」と「この配布形態で
    ///   選んでよい値」の違いを見ない — sysex で keychain-reference が保存済み、
    ///   あるいは appex で root-file が保存済みのまま（例: 別 packaging の
    ///   ビルドで一度保存した後にアプリだけ入れ替えた）だと、そのまま
    ///   繋がらない lane を「明示」扱いで返してしまう。
    ///
    /// I/O を持たないので App Group コンテナが見えない環境（`swift test` の既定）
    /// でも直接検証できる。
    nonisolated static func resolveCurrent(storedRawValue: String?, packaging: AppPackaging) -> CredentialStrategy {
        let fallback = AppPackaging.defaultStrategy(for: packaging)
        guard let storedRawValue else { return fallback }
        let trimmed = storedRawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolution = CredentialStrategy.resolve(configuration: [
            CredentialStrategy.configurationKey: trimmed
        ])
        // ★ 非明示（設定が無い・壊れている・legacy）、または明示だが配布形態の
        //   選択肢に無い値は packaging の既定へ倒す。`resolution.strategy` を
        //   条件抜きでそのまま返すと、appex 版でも rootFile に倒れたり、
        //   sysex 版が keychain-reference を採用してしまったりする。
        guard resolution.wasExplicit,
              AppPackaging.selectableStrategies(for: packaging).contains(resolution.strategy) else {
            return fallback
        }
        return resolution.strategy
    }

    /// 配布形態に**合わない** lane は保存を拒否する。合っていれば nil。
    ///
    /// ★ fail-closed: 判定を「保存してみて後で気づく」形にしない。sysex 版から
    ///   keychainReference を保存できると、次の接続は必ず失敗するのに設定は
    ///   「保存しました」と出る（黙った詰み。WP1 の self-audit 指摘 P1）。
    /// ★ 理由は**選べる lane を名指しする**。「無効です」だけでは利用者が直せない。
    nonisolated static func rejection(of strategy: CredentialStrategy,
                          for packaging: AppPackaging) -> String? {
        let selectable = AppPackaging.selectableStrategies(for: packaging)
        guard !selectable.contains(strategy) else { return nil }
        let offered = selectable.map(\.displayName).joined(separator: " / ")
        return "この配布形態（\(packaging.rawValue)）では「\(strategy.displayName)」は選べません。"
            + "選べるのは「\(offered)」です。"
    }

    /// 選択を保存し、**書けたことを読み直して確かめる**。
    /// 失敗したら理由を返す（黙って捨てない）。
    ///
    /// ★ 計画 C C16: 読み戻しは**バイト列で**比べる。lane へ解決し直して比べると、
    ///   読み戻しが別の値でも同じ lane へ倒れるとき（例: 既定の lane を保存して
    ///   読めない・壊れている）に「保存しました」になる。
    @discardableResult
    static func save(_ strategy: CredentialStrategy,
                     packaging: AppPackaging = AppPackaging.current,
                     storage: ProfileStorage? = nil) -> String? {
        if let reason = rejection(of: strategy, for: packaging) { return reason }
        let storage = storage ?? defaultStorage()
        let written = Data((strategy.rawValue + "\n").utf8)
        storage.write(written)
        let readBack: Data?
        do {
            readBack = try storage.read()
        } catch ProfileStorageError.containerUnavailable {
            return "App Group コンテナが取れません。"
        } catch {
            return "経路の設定を保存できませんでした: \(ErrorDiagnostics.errorCaseName(error))"
        }
        guard readBack == written else {
            return "経路の設定を保存できましたが、読み戻すと違う値でした（保存先が書き込みを受け付けていません）。"
        }
        return nil
    }
}
