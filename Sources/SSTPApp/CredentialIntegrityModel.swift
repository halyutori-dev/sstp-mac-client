// CredentialIntegrityModel.swift — ジャーナルの照合を回し、画面へ出す（V3 WP-A）。
//
// ★ ここが「起動時と各コミット後に照合する」唯一の駆動点。照合の規則そのものは
//   `CredentialReconciler`（純粋関数）が持ち、このクラスは
//     1. **永続化済み**プロファイルを読み直す（メモリ上の値を使わない）
//     2. キーチェーンへ存在を訊く（`credentialExists`。throw は「確認不能」）
//     3. 出たアクションを実行する（削除は throwing delete で確認する）
//     4. 結果をジャーナルへ書き戻し、画面へ出す
//   だけを行う。
//
// ★ 自動で削除するのは**旧世代の retire だけ**（新世代が永続化済み参照から
//   確認できたときに限る）。`orphanSuspected` は自動削除しない — 利用者が
//   GUI の削除ボタンを押したときに、もう一度永続化済み参照を読み直して
//   不一致を再確認してから消す（`deleteOrphan`）。

import Foundation
import SSTPCore
import SSTPMacIdentity
import SSTPKeychain

/// キーチェーン項目の**存在確認**の経路。`credentialExists` は確認自体が
/// 失敗したら throw する（`hasCredential` の `try?` を使ってはならない —
/// 確認失敗を「無い」と読む fail-open になる）。テストは fake を注入する。
protocol CredentialItemProbing {
    func exists(profileID: UUID) throws -> Bool
}

struct ProductionCredentialItemProbe: CredentialItemProbing {
    func exists(profileID: UUID) throws -> Bool {
        try KeychainCredentialStore.credentialExists(profileID: profileID, scope: .production)
    }
}

@MainActor
final class CredentialIntegrityModel: ObservableObject, CredentialJournalWriting {

    /// 未処理のエントリ。0 件でも**必ず文を出す**（`summary`）。
    @Published private(set) var entries: [CredentialJournalEntry] = []
    /// 参照先の項目が無い世代（再入力が必要）。値は対象のプロファイル。
    @Published private(set) var reentryNeeded: [UUID: UUID] = [:]
    /// 存在を確認できなかった世代。**不在と読まない。**
    @Published private(set) var unverifiable: [UUID] = []
    /// `summary` の文をどこから作るか。照合前と、照合できなかった 2 経路は件数から作らない。
    private enum SummaryBasis {
        case notReconciled
        case journalUnreadable
        case profilesUnreadable
        case counts
    }
    @Published private var summaryBasis: SummaryBasis = .notReconciled
    /// 直近の失敗。**黙って捨てない。**
    @Published private(set) var lastError: String?

    let journalStore: CredentialJournalStore
    private let profiles: ProfileStoreObject
    private let probe: CredentialItemProbing
    private let remover: CredentialItemRemoving

    init(profiles: ProfileStoreObject,
         journalStore: CredentialJournalStore = CredentialJournalStore(),
         probe: CredentialItemProbing = ProductionCredentialItemProbe(),
         remover: CredentialItemRemoving = ProductionCredentialItemRemover()) {
        self.profiles = profiles
        self.journalStore = journalStore
        self.probe = probe
        self.remover = remover
    }

    /// 照合。起動時と各コミット後に呼ぶ。
    ///
    /// 自動で行うのは**旧世代の削除だけ**。孤児の疑いは一覧に出すだけで、
    /// 削除は `deleteOrphan`（利用者操作）に限る。
    func reconcile() {
        var failures: [String] = []

        guard !journalStore.isReadOnly else {
            // 壊れている / 読めない。何も削除せず、理由を出す（上書きもしない）。
            lastError = journalStore.lastError
            entries = []
            reentryNeeded = [:]
            unverifiable = []
            summaryBasis = .journalUnreadable
            return
        }

        // ★ 根拠は**永続化済み**のプロファイルだけ。1 件でも読めなければ
        //   照合そのものを止める（読めなかった 1 件が参照していた世代を
        //   「参照されていない」と誤判定するのを防ぐ）。
        let persisted: [ConnectionProfile]
        do {
            persisted = try profiles.persistedProfiles()
        } catch {
            lastError = "保存された接続先を読み直せなかったため、照合しませんでした（\(ErrorDiagnostics.errorCaseName(error))）。"
            // 前回の判定を持ち越さない（古い「再入力が必要」を新しい事実のように見せない）。
            reentryNeeded = [:]
            unverifiable = []
            entries = journalStore.journal.entries
            summaryBasis = .profilesUnreadable
            return
        }

        let outcome = CredentialReconciler.reconcile(
            journal: journalStore.journal,
            persistedProfiles: persisted,
            exists: { try probe.exists(profileID: $0) })

        // 状態の昇格を**先に**永続化する。アクションの実行中に落ちても、
        // 次の起動が同じ結論から再開できる。
        var working = outcome.journal
        if working != journalStore.journal {
            do {
                try journalStore.save(working)
            } catch {
                failures.append("資格情報の記録を保存できませんでした（\(error)）。")
            }
        }

        var reentry: [UUID: UUID] = [:]
        var unconfirmed: [UUID] = []

        for action in outcome.actions {
            switch action {
            case .retireOldGeneration(let profileID, let generation, let old):
                do {
                    // throwing delete: 削除後の残存まで確認する（`hasCredential` は使わない）。
                    try remover.delete(generation: old)
                    working.forget(profile: profileID, generation: generation)
                } catch {
                    if var entry = working.entry(profile: profileID, generation: generation) {
                        entry.state = .retireFailed
                        working.upsert(entry)
                    }
                    failures.append("旧世代の資格情報を削除できませんでした（\(error)）。")
                }
            case .requireReentry(let profileID, let generation):
                reentry[generation] = profileID
            case .unverifiable(_, let generation):
                unconfirmed.append(generation)
            }
        }

        if working != journalStore.journal {
            do {
                try journalStore.save(working)
            } catch {
                failures.append("資格情報の記録を保存できませんでした（\(error)）。")
            }
        }

        reentryNeeded = reentry
        unverifiable = unconfirmed
        refresh()
        lastError = failures.isEmpty ? nil : failures.joined(separator: " ")
    }

    /// 利用者が押した「削除」。**押されたときにもう一度**永続化済み参照を読み直し、
    /// 不一致を再確認してから削除する。
    ///
    /// ★ 照合の結果（画面に並んでいる行）を根拠に消してはならない。行が描かれた
    ///   後に利用者が保存を変えていることがある。
    func deleteOrphan(_ entry: CredentialJournalEntry) {
        let persisted: [ConnectionProfile]
        do {
            persisted = try profiles.persistedProfiles()
        } catch {
            lastError = "保存された接続先を読み直せなかったため、削除しませんでした（\(ErrorDiagnostics.errorCaseName(error))）。"
            return
        }

        switch CredentialReconciler.confirmOrphanDeletion(entry: entry,
                                                          persistedProfiles: persisted) {
        case .refuse(let reason):
            // 参照が戻っているなら、一覧の状態もその場で直す。
            // `reconcile()` は成功時に `lastError` を消すので、**拒否の理由を
            // そのあとで置く**（消えると「押したのに何も起きない」に見える）。
            reconcile()
            lastError = reason
        case .delete(let generation):
            do {
                try remover.delete(generation: generation)
            } catch {
                lastError = "この資格情報を削除できませんでした（\(error)）。"
                return
            }
            var next = journalStore.journal
            // ★ 計画 C C2（§5 S7）: 旧世代は記録から**忘れない**。押された行の値ではなく
            //   ディスク由来のエントリの旧世代を使う（行が描かれた後に記録が変わりうる）。
            let recorded = next.entry(profile: entry.profileID, generation: entry.generation)
                ?? entry
            next.forget(profile: entry.profileID, generation: entry.generation)
            if let successor = CredentialReconciler.successorTrackingPreviousGeneration(
                of: recorded, in: next, persistedProfiles: persisted) {
                next.entries.append(successor)
            }
            do {
                try journalStore.save(next)
                lastError = nil
            } catch {
                lastError = "削除しましたが、記録を更新できませんでした（\(error)）。"
            }
            // 消した世代についての前回の判定を持ち越さない（件数が合わなくなる）。
            reentryNeeded[generation] = nil
            unverifiable.removeAll { $0 == generation }
            refresh()
        }
    }

    /// 一覧に出す接続先の名前（表示用。無ければ削除済みと明示する）。
    func profileName(for entry: CredentialJournalEntry) -> String {
        profiles.profileSet.profiles.first { $0.id == entry.profileID }?.name
            ?? "（削除された接続先）"
    }

    // MARK: - CredentialJournalWriting

    func record(profile: UUID, generation: UUID, previousGeneration: UUID?,
                state: CredentialJournalState) throws {
        do {
            try journalStore.record(profile: profile, generation: generation,
                                    previousGeneration: previousGeneration, state: state)
        } catch {
            noteJournalFailure(ErrorDiagnostics.errorCaseName(error))
            throw error
        }
        refresh()
    }

    func forget(profile: UUID, generation: UUID) throws {
        do {
            try journalStore.forget(profile: profile, generation: generation)
        } catch {
            noteJournalFailure(ErrorDiagnostics.errorCaseName(error))
            throw error
        }
        refresh()
    }

    func noteJournalFailure(_ message: String) {
        lastError = "資格情報の記録を保存できませんでした（\(message)）。"
    }

    func reconcileAfterCommit() {
        reconcile()
    }

    // MARK: - 画面へ出す値の更新

    private func refresh() {
        entries = journalStore.journal.entries
        summaryBasis = .counts
    }

    /// 画面に出す 1 行。
    ///
    /// ★ 「何も描かない」組み合わせを作らない。0 件にも**必ず文がある**
    ///   （描かれない状態は利用者に「起きていない」と読まれる）。
    ///
    /// ★ 計画 B WP19 段 6: 以前は `refresh()` が派生値を保持していた。いまは
    ///   `summaryBasis` と `entries` / `unverifiable` / `reentryNeeded` から導出する。
    ///   入力はすべて `@Published` なので、`@ObservedObject` で読む画面は保持値のときと
    ///   同じく `objectWillChange` で再評価される。文の組み立ては特性化テスト
    ///   （`CredentialIntegrityModelTests` の 6 節）が固定する。
    var summary: String {
        switch summaryBasis {
        case .notReconciled:
            return "まだ照合していません。"
        case .journalUnreadable:
            return "資格情報の記録を読めないため、照合できません。"
        case .profilesUnreadable:
            return "保存された接続先を読み直せないため、照合できません。"
        case .counts:
            var summary: String
            if entries.isEmpty {
                summary = "未処理の資格情報はありません。"
            } else {
                summary = "未処理の資格情報が \(entries.count) 件あります。"
            }
            if !unverifiable.isEmpty {
                summary += " うち \(unverifiable.count) 件は状態を確認できませんでした。"
            }
            if !reentryNeeded.isEmpty {
                summary += " うち \(reentryNeeded.count) 件はパスワードの再入力が必要です。"
            }
            return summary
        }
    }

    /// この世代は「参照先の項目が無い（再入力が必要）」か。
    func needsReentry(_ entry: CredentialJournalEntry) -> Bool {
        reentryNeeded[entry.generation] != nil
    }

    /// この世代は「状態を確認できなかった」か。**不在と読まない。**
    func isUnverifiable(_ entry: CredentialJournalEntry) -> Bool {
        unverifiable.contains(entry.generation)
    }
}
