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

    private static func arg(_ flag: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    /// 名前で 1 件消す。削除が永続化されるかを別プロセスで確かめるため。
    @MainActor
    static func remove(named name: String, in store: ProfileStoreObject) -> Bool {
        guard let target = store.profileSet.profiles.first(where: { $0.name == name })
        else { return false }
        store.remove(id: target.id)
        return true
    }

    static func run(add: Bool) -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        Task { @MainActor in
            // ★ まず「UserDefaults そのものが跨プロセスで残るか」を切り分ける。
            //   ここが残らないなら、原因は ProfileStore のロジックではなく
            //   保存先（サンドボックス／bundle identifier）の側。
            say("bundleID=\(Bundle.main.bundleIdentifier ?? "nil")")
            say("bundlePath=\(Bundle.main.bundlePath)")
            let canary = UserDefaults.standard.string(forKey: "canary")
            say("canary(読み)=\(canary ?? "nil")")
            UserDefaults.standard.set("written", forKey: "canary")
            say("canary(書き直後)=\(UserDefaults.standard.string(forKey: "canary") ?? "nil")")
            if let container = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier:
                                "2U5G544JTD.com.ratrun.sstpclient") {
                say("groupContainer=\(container.path)")
            } else {
                say("groupContainer=nil")
            }
            say("home=\(NSHomeDirectory())")

            let store = ProfileStoreObject()
            if let error = store.lastError { say("WARN \(error)") }

            if let spec = arg("--profile-set-auto") {
                // 形式: "<名前>=on|off"
                let parts = spec.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2,
                      let target = store.profileSet.profiles.first(where: { $0.name == parts[0] })
                else { say("NOT FOUND \(spec)"); exit(1) }
                var updated = target
                updated.autoReconnect = (parts[1] == "on")
                do {
                    try store.save(updated)
                    say("AUTO \(parts[0])=\(updated.autoReconnect)")
                } catch {
                    say("FAILED \(error)"); exit(1)
                }
            }
            if let name = arg("--profile-remove") {
                say(remove(named: name, in: store) ? "REMOVED \(name)" : "NOT FOUND \(name)")
            }
            if add {
                let name = arg("--profile-add") ?? "PROBE"
                do {
                    let profile = try ConnectionProfile.make(
                        name: name,
                        host: arg("--host") ?? "probe.example.com",
                        port: Int(arg("--port") ?? "8443") ?? 8443,
                        sni: arg("--sni") ?? "",
                        username: arg("--user") ?? "probeuser")
                    try store.save(profile)
                    say("ADDED \(name)")
                } catch {
                    say("FAILED \(error)")
                    exit(1)
                }
            }

            if let name = arg("--profile-select") {
                if let target = store.profileSet.profiles.first(where: { $0.name == name }) {
                    store.select(id: target.id)
                    say(store.profileSet.selectedID == target.id
                        ? "SELECTED \(name)" : "SELECT FAILED \(name)")
                } else {
                    say("NOT FOUND \(name)")
                    exit(1)
                }
            }

            // 保存に失敗していたら**ここで落とす**。probe が緑を返すと意味が無い。
            if let error = store.lastError {
                say("FAILED 保存の検証が通らなかった: \(error)")
                exit(1)
            }

            say("count=\(store.profileSet.profiles.count)")
            for p in store.profileSet.profiles {
                let mark = store.profileSet.selectedID == p.id ? "*" : " "
                say(" \(mark) \(p.name) | \(p.destinationLabel) | user=\(p.username)"
                    + " | reconnect=\(p.autoReconnect ? "on" : "off")")
            }
            // 保存先を印字する（どこに書いたか分からない検証は検証ではない）。
            let storage = GroupContainerFileStorage()
            say("保存先=\(storage.path)")
            say("保存先の実在=\(FileManager.default.fileExists(atPath: storage.path))")
            exit(0)
        }
        dispatchMain()
    }
}
