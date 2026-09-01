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
//   保存済みの両 legacy 値は読み込み時に rootFile へ明示移行する。

import Foundation
import SSTPCore

enum CredentialStrategyStore {

    static let fileName = "credential-strategy.v1.txt"

    /// 既定。**fail-closed 側**（`CredentialStrategy` と同じ向き）。
    static let fallback: CredentialStrategy = CredentialStrategy.fallbackForUnknownValue

    private static var url: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppGroup.identifier)?
            .appendingPathComponent(fileName)
    }

    /// 実際の保存先（診断で見たいので公開する）。
    static var path: String { url?.path ?? "(コンテナが取れない)" }

    /// いまの選択。読めない・壊れている・未知の値なら `fallback`。
    /// 保存済みのlegacy laneは rootFileへ書き戻して明示移行する。
    static var current: CredentialStrategy {
        guard let url,
              let raw = try? String(contentsOf: url, encoding: .utf8) else { return fallback }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolution = CredentialStrategy.resolve(configuration: [
            CredentialStrategy.configurationKey: trimmed
        ])
        if trimmed == CredentialStrategy.systemKeychain.rawValue
            || trimmed == CredentialStrategy.appSupplied.rawValue {
            // Do not keep retrying a known-broken lane on every launch. The
            // write is best-effort; resolution still remains rootFile if the
            // container is unavailable or read-only.
            try? Data((CredentialStrategy.rootFile.rawValue + "\n").utf8)
                .write(to: url, options: [.atomic])
        }
        return resolution.strategy
    }

    /// 選択を保存し、**書けたことを読み直して確かめる**。
    /// 失敗したら理由を返す（黙って捨てない）。
    @discardableResult
    static func save(_ strategy: CredentialStrategy) -> String? {
        guard CredentialStrategy.availableCases.contains(strategy) else {
            return "この資格情報経路は無効です。root-file を選択してください。"
        }
        guard let url else { return "App Group コンテナが取れません。" }
        do {
            try Data((strategy.rawValue + "\n").utf8).write(to: url, options: [.atomic])
        } catch {
            return "経路の設定を保存できませんでした: \(error.localizedDescription)"
        }
        guard current == strategy else {
            return "経路の設定を保存できましたが、読み戻すと違う値でした（保存先が書き込みを受け付けていません）。"
        }
        return nil
    }
}
