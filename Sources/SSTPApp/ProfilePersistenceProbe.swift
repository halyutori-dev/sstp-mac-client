#if SSTP_PROBES

// ProfilePersistenceProbe.swift — `--profile-add` / `--profile-list`。
//
// ★ 存在理由: 「保存できる」は**プロセスを跨いで残る**という意味であって、
//   画面に 1 件出ていることではない。初回起動で種を 1 件入れる実装なので、
//   保存が壊れていても一覧は常に「1 件」に見える — **種が失敗を隠す**。
//   だから別プロセスで読み直す経路を用意する。
//
// 製品と同じ `ProfileStoreObject`（既定の `UserDefaultsProfileStorage`）を通る。
// 別経路で検証すると「検証したものと動くものが違う」になるので、ここは必ず同じ型を使う。

import Foundation
import SSTPCore

enum ProfilePersistenceProbe {

    private static func say(_ s: String) { print(s); fflush(stdout) }

    private static func arg(_ flag: String, in arguments: [String]) -> String? {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }

    /// 名前で 1 件消した結果。
    ///
    /// ★ 3 値にする理由: 「見つからなかった」と「見つかったが read-only で消せなかった」は
    ///   別の事実である。2 値だと read-only のときに `NOT FOUND` か `REMOVED` の
    ///   どちらかを嘘として出すことになる（どちらも実際に起きたことではない）。
    enum RemoveOutcome: String {
        case removed = "REMOVED"
        case notFound = "NOT FOUND"
        case refused = "REFUSED (read-only)"
    }

    /// 名前で 1 件消す。削除が永続化されるかを別プロセスで確かめるため。
    @MainActor
    static func remove(named name: String, in store: ProfileStoreObject) -> RemoveOutcome {
        guard let target = store.profileSet.profiles.first(where: { $0.name == name })
        else { return .notFound }
        return store.remove(id: target.id) ? .removed : .refused
    }

    static func run(add: Bool, arguments: [String]) -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        Task { @MainActor in
            let store = ProfileStoreObject()
            if let error = store.lastError { say("WARN \(error)") }
            // ★ WP15: 連続操作では後の成功が `lastError` を消すので、途中の失敗は
            //   各操作の戻り値（確認済みの永続化か）でその場で捕まえる。
            var firstFailure: String?
            @MainActor func noteUnverified(_ verified: Bool) {
                if !verified, firstFailure == nil { firstFailure = store.lastError ?? "" }
            }

            if let spec = arg("--profile-set-auto", in: arguments) {
                // 形式: "<名前>=on|off"
                let parts = spec.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2,
                      let target = store.profileSet.profiles.first(where: { $0.name == parts[0] })
                else { say("NOT FOUND \(spec)"); exit(1) }
                var updated = target
                updated.autoReconnect = (parts[1] == "on")
                do {
                    noteUnverified(try store.save(updated))
                    say("AUTO \(parts[0])=\(updated.autoReconnect)")
                } catch {
                    say("FAILED \(error)"); exit(1)
                }
            }
            if let name = arg("--profile-remove", in: arguments) {
                say("\(remove(named: name, in: store).rawValue) \(name)")
                // `remove(named:in:)` は列挙値で返す（REFUSED = 確認できなかった）ので、
                // 直後の `lastError`（この操作の失敗はここに残る）で途中の失敗を拾う。
                noteUnverified(store.lastError == nil)
            }
            if add {
                let name = arg("--profile-add", in: arguments) ?? "PROBE"
                do {
                    let profile = try ConnectionProfile.make(
                        name: name,
                        host: arg("--host", in: arguments) ?? "probe.example.com",
                        port: Int(arg("--port", in: arguments) ?? "8443") ?? 8443,
                        sni: arg("--sni", in: arguments) ?? "",
                        username: arg("--user", in: arguments) ?? "probeuser")
                    noteUnverified(try store.save(profile))
                    say("ADDED \(name)")
                } catch {
                    say("FAILED \(error)")
                    exit(1)
                }
            }

            if let name = arg("--profile-select", in: arguments) {
                if let target = store.profileSet.profiles.first(where: { $0.name == name }) {
                    noteUnverified(store.select(id: target.id))
                    say(store.profileSet.selectedID == target.id
                        ? "SELECTED \(name)" : "SELECT FAILED \(name)")
                } else {
                    say("NOT FOUND \(name)")
                    exit(1)
                }
            }

            // 保存に失敗していたら**ここで落とす**。probe が緑を返すと意味が無い。
            //   最後の `lastError` だけでなく、途中で確認できなかった操作も数える。
            if let error = firstFailure ?? store.lastError {
                say("FAILED 保存の検証が通らなかった: \(error)")
                exit(1)
            }

            say("count=\(store.profileSet.profiles.count)")
            for p in store.profileSet.profiles {
                let mark = store.profileSet.selectedID == p.id ? "*" : " "
                say(" \(mark) \(p.name) | \(p.destinationLabel) | user=\(p.username)"
                    + " | reconnect=\(p.autoReconnect ? "on" : "off")")
            }
            // ★ 保存先は**問題があるときだけ**出す。
            //   毎回出すと、他のスクリプトの出力の中で本題が埋まる
            //   （実際に埋まった: 診断行が 10 行以上並び、`canary(読み)=nil` が
            //    失敗のように読めた）。
            let storage = GroupContainerFileStorage()
            if !FileManager.default.fileExists(atPath: storage.path) {
                say("WARN 保存ファイルが無い: \(storage.path)")
            }
            exit(0)
        }
        dispatchMain()
    }
}

#endif
