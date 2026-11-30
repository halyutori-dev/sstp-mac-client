// ProfileStoreInspect.swift — `--profile-store-inspect`。
// 出荷版に残る診断入口その 3（V3 WP-B 決定 4・5）。
//
// ★ なぜ出荷版の入口が要るか: 保存ファイルは App Group コンテナの中、旧項目は
//   キーチェーンの中にあり、どちらも TCC / entitlement で守られている。
//   外から `ls` や `security` で覗くと「無い」に見えるので、
//   **署名済みのこのアプリ自身に訊く**以外に観測手段が無い。
//   これが無いと「移行できていないのに移行済みに見える」を切り分けられない。
//
// ★ 出すのは**形だけ**: 件数・真偽値・OSStatus・バイト数。接続名・ホスト・SNI・
//   ユーザーID の値は一切出さない（`ProfileStoreInspectTests` が合成値の流し込みと
//   ソース走査の両方で固定する）。
//
// ★ **書かない**: 保存経路（`ProfileStoreObject`）を通さず、読み取りと復元だけを
//   する。診断が保存を書き換えたら、観測が対象を変えてしまう。
//   ここが `ProfileStoreObject` を作らないことも pin している。
//
// ★ 旧（ファイル型 login）キーチェーンの項目は**検出だけ**する。削除は利用者の
//   承認が要る操作なので、コードからは触らない（報告に載せて人に委ねる）。

import Foundation
@preconcurrency import Security
import SSTPCore
import SSTPMacIdentity
import SSTPKeychain

enum ProfileStoreInspect {

    /// 保存ファイルの読み取り結果。パスも中身も出さない。
    enum ReadOutcome: Equatable {
        case ok(byteCount: Int)
        case absent
        case failed(code: Int)
        /// App Group コンテナ自体が解決できない（entitlement 無し等）。
        /// ★ self-audit 指摘: `ProfileStorageError.containerUnavailable` を NSError の
        ///   code に落とすと 0 になり「エラー無し」に読める。名前で出す。
        case containerUnavailable
    }

    /// 復元結果。`failed` は保存全体の破損（トップレベルが読めない）。
    enum DecodeOutcome: Equatable {
        /// 読めていないので復元を試していない（read が absent / failed）。
        case notAttempted
        case decoded(ProfileSet, dropped: Int)
        case failed
    }

    /// 旧（ファイル型 login）キーチェーンに残っている同 service の項目。
    enum LegacyOutcome: Equatable {
        case absent
        case present(uuidAccounts: Int, otherAccounts: Int)
        case unavailable(status: Int32)
    }

    /// 資格情報ジャーナル（`CredentialJournal`）の要約（V3 WP-C2 追加 D）。
    /// **UUID も値も出さない** — 状態ごとの件数だけ。
    enum JournalOutcome: Equatable {
        case absent
        case ok(counts: JournalStateCounts)
        /// 読めない／壊れている。**エラーの説明文字列は出さない**（decode エラーの
        ///   debug description に元データの断片が混じりうるため）。case 名だけ出す。
        case error(String)
    }

    /// `CredentialJournalState` ごとの件数。UUID・時刻など値を持つフィールドは
    /// 一切含めない。
    struct JournalStateCounts: Equatable {
        var preparing = 0
        var prepared = 0
        var published = 0
        var retireFailed = 0
        var publicationUncertain = 0
        var orphanSuspected = 0
        /// entries の件数そのもの（状態ごとの件数を手で足さない）。
        private(set) var total = 0

        init() {}

        init(entries: [CredentialJournalEntry]) {
            total = entries.count
            for entry in entries {
                switch entry.state {
                case .preparing:            preparing += 1
                case .prepared:             prepared += 1
                case .published:            published += 1
                case .retireFailed:         retireFailed += 1
                case .publicationUncertain: publicationUncertain += 1
                case .orphanSuspected:      orphanSuspected += 1
                }
            }
        }
    }

    /// 印字する 1 つの文字列を作る**純粋関数**。I/O を持たないので、合成の
    /// `ProfileSet` を流して「値が出ていないこと」を実際に確かめられる。
    static func report(read: ReadOutcome, decode: DecodeOutcome,
                       legacy: LegacyOutcome, journal: JournalOutcome = .absent) -> String {
        var lines = ["profile-store-inspect"]
        switch read {
        case .ok(let byteCount): lines.append("read: ok bytes=\(byteCount)")
        case .absent:            lines.append("read: absent")
        case .failed(let code):  lines.append("read: error code=\(code)")
        case .containerUnavailable: lines.append("read: error container-unavailable")
        }
        switch decode {
        case .notAttempted:
            lines.append("decode: not-attempted")
        case .failed:
            // 復元できていないので件数もプロファイル行も出さない
            // （出せる事実が無いのに 0 件と書くと「空の保存」と読める）。
            lines.append("decode: failed")
        case .decoded(let set, let dropped):
            lines.append("decode: ok dropped=\(dropped)")
            lines.append("count: \(set.profiles.count)")
            lines.append("selected: \(set.selected == nil ? "absent" : "present")")
            lines.append("needs-migration: \(set.credentialMigrationCount)")
            for (index, profile) in set.profiles.enumerated() {
                lines.append("profile[\(index)]:"
                             + " hasUsername=\(!profile.username.isEmpty)"
                             + " hasCredentialID=\(!profile.needsCredentialMigration)"
                             + " selected=\(set.selectedID == profile.id)")
            }
        }
        switch legacy {
        case .absent:
            lines.append("legacy-login-keychain: absent")
        case .present(let uuidAccounts, let otherAccounts):
            lines.append("legacy-login-keychain: present"
                         + " uuid-accounts=\(uuidAccounts)"
                         + " other-accounts=\(otherAccounts)")
        case .unavailable(let status):
            lines.append("legacy-login-keychain: unavailable status=\(status)")
        }
        switch journal {
        case .absent:
            lines.append("credential-journal: absent")
        case .ok(let counts):
            lines.append("credential-journal: ok entries=\(counts.total)"
                         + " preparing=\(counts.preparing) prepared=\(counts.prepared)"
                         + " published=\(counts.published) retireFailed=\(counts.retireFailed)"
                         + " publicationUncertain=\(counts.publicationUncertain)"
                         + " orphanSuspected=\(counts.orphanSuspected)")
        case .error(let caseName):
            lines.append("credential-journal: error \(caseName)")
        }
        return lines.joined(separator: "\n")
    }

    /// ジャーナルを読み、状態ごとの件数へ整形する（V3 WP-C2 追加 D）。
    ///
    /// ★ `CredentialJournalStore` を経由しない: そちら側の `lastError` は
    ///   decode エラーの `String(describing:)` をそのまま埋め込むので、
    ///   元データの断片が混じりうる（「値を出さない」という診断の規律に合わない）。
    ///   ここでは自分で decode し、**case 名だけ**を取り出す。
    @MainActor
    static func inspectJournal(storage: ProfileStorage) -> JournalOutcome {
        let data: Data?
        do {
            data = try storage.read()
        } catch ProfileStorageError.containerUnavailable {
            return .error("containerUnavailable")
        } catch {
            return .error("readFailed")
        }
        guard let data else { return .absent }
        do {
            let journal = try CredentialJournal.decode(data)
            return .ok(counts: JournalStateCounts(entries: journal.entries))
        } catch let error as CredentialJournalError {
            return .error(error.caseName)
        } catch {
            return .error("unknown")
        }
    }

    /// 旧（ファイル型 login）キーチェーンに service 一致の項目が残っているかを数える。
    ///
    /// ★ `kSecUseDataProtectionKeychain: false` を**明示する**。既定は呼び出し側の
    ///   entitlement で変わるので、明示しないと「どちらのキーチェーンを見た報告か」が
    ///   決まらない。
    ///
    /// ★ 値は取らない（`kSecReturnData` を使わない）。数えるのは件数と、account が
    ///   UUID の形かどうかだけ。旧々方式は account にユーザー名を入れていたので、
    ///   UUID でない account は「平文のユーザー名がキーチェーンの属性に残っている」
    ///   ことを意味する。**この関数はテストから呼ばない**（利用者の実項目に触れる）。
    static func scanLegacyLoginKeychain() -> LegacyOutcome {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainCredentialStore.service,
            kSecUseDataProtectionKeychain as String: false,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return .absent }
        guard status == errSecSuccess else { return .unavailable(status: status) }
        guard let items = out as? [[String: Any]] else { return .unavailable(status: -1) }
        var uuidAccounts = 0
        var otherAccounts = 0
        for item in items {
            if let account = item[kSecAttrAccount as String] as? String,
               UUID(uuidString: account) != nil {
                uuidAccounts += 1
            } else {
                otherAccounts += 1
            }
        }
        guard uuidAccounts + otherAccounts > 0 else { return .absent }
        return .present(uuidAccounts: uuidAccounts, otherAccounts: otherAccounts)
    }

    /// `main.swift` から呼ばれる入口。`--verify-symbols` と同じ argv 形式
    /// （argc == 2・値を取らない）。
    @MainActor
    static func run() -> Never {
        let storage = GroupContainerFileStorage()
        let read: ReadOutcome
        let decode: DecodeOutcome
        do {
            if let data = try storage.read() {
                read = .ok(byteCount: data.count)
                do {
                    let result = try ProfileSet.decodeTolerant(data)
                    decode = .decoded(result.profileSet, dropped: result.dropCount)
                } catch {
                    decode = .failed
                }
            } else {
                read = .absent
                decode = .notAttempted
            }
        } catch ProfileStorageError.containerUnavailable {
            read = .containerUnavailable
            decode = .notAttempted
        } catch {
            read = .failed(code: (error as NSError).code)
            decode = .notAttempted
        }
        let journalStorage = GroupContainerFileStorage(fileName: CredentialJournalStore.fileName)
        let journal = inspectJournal(storage: journalStorage)
        print(report(read: read, decode: decode, legacy: scanLegacyLoginKeychain(),
                     journal: journal))
        exit(0)
    }
}
