// SSTPVPNManager.swift — NETunnelProviderManager の管理（構成の保存・接続・切断・状態）。
//
// ★ 構成は `providerConfiguration["profileID"]` で識別する（`managers.first` を使わない）。
//   同じ profileID の構成が複数見つかったら（保存の競合などで生じうる）、保存時に余分を消し、
//   削除時は全部消す（設定アプリに孤児を残さない。監査 round 2）。
// ★ 同じ profileID への save / remove は同時に 1 つだけ。印は最初の await より前に立てる。
// ★ 状態の観測（iOS 実機で EXC_RESOURCE / Mach port 枯渇を起こした教訓）:
//   `loadAllFromPreferences()` は新しい NEVPNConnection を作り、その生成で NE が
//   NEVPNStatusDidChange を投げる。通知で読み直すと通知 → 読み直し → 通知 … が止まらない。
//   ⇒ 通知では**手元の manager の `connection.status` を読むだけ**。構成一覧の読み直しは
//     明示の操作（save / remove / connect / refresh）と、低頻度のポーリングだけ。
//   通知だけでは黙って観測が止まることがある（既存 macOS 版の実測）ので、1 秒ごとに
//   手元の状態を読むポーリングを併用し、最初の tick と以後 15 tick ごとに構成一覧を読み直す
//   （`StatusPollSchedule`）。iOS 実機（iPhone 16 Pro Max）では手元の connection.status が
//   connected まで更新されることを確認した。macOS で手元の status が更新されない場合も、
//   15 秒ごとの読み直しで追いつく。
// ★ on-demand は使わない（利用者の切断と戦う）。

import Foundation
@preconcurrency import NetworkExtension
import SSTPCore
import SSTPKeychain

extension SSTPStatus {
    public init(_ status: NEVPNStatus) {
        switch status {
        case .invalid: self = .invalid
        case .disconnected: self = .disconnected
        case .connecting: self = .connecting
        case .connected: self = .connected
        case .reasserting: self = .reasserting
        case .disconnecting: self = .disconnecting
        @unknown default: self = .invalid
        }
    }
}

public enum SSTPManagerError: Error, Equatable, Sendable {
    case notFound(UUID)
    case passwordNotStored
    /// keychain の項目の username が構成の username と違う。パスワードを保存し直すこと。
    case credentialUsernameMismatch
    /// 同じ構成への保存・削除が進行中。
    case busy(UUID)
    /// keychain の失敗。case 名だけ（値・username を含まない）。
    case keychain(String)
}

/// ポーリングの 1 tick で何をするか。最初の tick で必ず読み直し、以後は `reloadEvery` tick に 1 回。
struct StatusPollSchedule {
    enum Action: Equatable { case readCache, reload }
    let reloadEvery: Int
    private var count = 0
    private var started = false
    init(reloadEvery: Int) { self.reloadEvery = reloadEvery }

    mutating func tick() -> Action {
        guard started else { started = true; return .reload }
        guard reloadEvery > 0 else { return .readCache }
        count += 1
        if count >= reloadEvery { count = 0; return .reload }
        return .readCache
    }
}

/// 読み直しの世代。結果は**単調に**採用する: 既に採用した世代より新しければ採用し、
/// 古ければ捨てる。古い読み直しが先に終わった場合も採用するので、呼び出し側（save など）は
/// 必ず自分の読み直しかそれより新しい結果を見る（「最新だけ採用」だと空の状態で動きうる）。
struct ReloadGenerations {
    private var issued: UInt64 = 0
    private var applied: UInt64 = 0
    mutating func begin() -> UInt64 { issued &+= 1; return issued }
    mutating func apply(_ generation: UInt64) -> Bool {
        guard generation > applied else { return false }
        applied = generation
        return true
    }
}

/// NE の構成一覧から、この SDK の構成を profileID ごとに選ぶ（純関数。NE に触れない）。
enum SSTPManagerSelection {
    struct Entry {
        let providerBundleIdentifier: String?
        let providerConfiguration: [String: Any]?
    }

    /// 重複から残す 1 つの位置: 動いているものを優先し、無ければ先頭（保存で稼働中のトンネルを消さない）。
    static func keeper(_ statuses: [SSTPStatus]) -> Int? {
        guard !statuses.isEmpty else { return nil }
        return statuses.firstIndex(where: \.isActive) ?? 0
    }

    /// profileID → 一覧での位置（重複も全部）。別の provider・壊れた構成は無視する。
    static func group(_ entries: [Entry], providerBundleIdentifier: String) -> [UUID: [Int]] {
        var out: [UUID: [Int]] = [:]
        for (i, e) in entries.enumerated() {
            guard e.providerBundleIdentifier == providerBundleIdentifier,
                  let raw = e.providerConfiguration?["profileID"] as? String,
                  let id = UUID(uuidString: raw) else { continue }
            out[id, default: []].append(i)
        }
        return out
    }
}

/// パスワードの保存・削除。値はログにも例外にも載せない。
public struct SSTPCredentialStore: Sendable {
    public let environment: SSTPEnvironment

    public init(environment: SSTPEnvironment) {
        self.environment = environment
    }

    /// `secret` は呼び出し側のバッファ。成功しても失敗しても戻る前にゼロで潰す。
    public func setPassword(_ secret: inout [UInt8], for configuration: SSTPConfiguration) throws {
        _ = try Self.store(&secret, for: configuration, scope: environment.keychainScope)
    }

    public func removePassword(for id: UUID) throws {
        do {
            try KeychainCredentialStore.delete(profileID: id, scope: environment.keychainScope)
        } catch {
            throw Self.wrap(error)
        }
    }

    /// 確認自体が失敗したら throw する（「無い」と読み替えない）。
    public func hasPassword(for id: UUID) throws -> Bool {
        do {
            return try KeychainCredentialStore.credentialExists(profileID: id, scope: environment.keychainScope)
        } catch {
            throw Self.wrap(error)
        }
    }

    func verifiedReference(for configuration: SSTPConfiguration) throws -> Data {
        try Self.verifiedReference(for: configuration, scope: environment.keychainScope)
    }

    // MARK: scope を受ける実体（テストは一時キーチェーンで呼ぶ）

    static func store(_ secret: inout [UInt8], for configuration: SSTPConfiguration,
                      scope: KeychainScope) throws -> Data {
        defer { for i in secret.indices { secret[i] = 0 } }
        do {
            return try KeychainCredentialStore.store(profileID: configuration.id,
                                                     username: configuration.username,
                                                     secret: &secret, scope: scope)
        } catch {
            throw wrap(error)
        }
    }

    /// 保存済み項目の永続参照を返す。ただし項目の username が構成の username と一致するときだけ。
    /// ★ provider は参照先の username で認証する。照合しないと「画面は bob、認証は alice」になる。
    static func verifiedReference(for configuration: SSTPConfiguration, scope: KeychainScope) throws -> Data {
        let reference: Data
        do {
            guard let found = try KeychainCredentialStore.persistentReference(profileID: configuration.id,
                                                                             scope: scope) else {
                throw SSTPManagerError.passwordNotStored
            }
            reference = found
            var resolved = try KeychainCredentialStore.resolve(persistentReference: found,
                                                               expectedUsername: configuration.username,
                                                               scope: scope)
            for i in resolved.secret.indices { resolved.secret[i] = 0 }
        } catch KeychainCredentialError.usernameMismatch {
            throw SSTPManagerError.credentialUsernameMismatch
        } catch let e as SSTPManagerError {
            throw e
        } catch {
            throw wrap(error)
        }
        return reference
    }

    static func wrap(_ error: Error) -> SSTPManagerError {
        .keychain((error as? KeychainCredentialError)?.caseName ?? "unknown")
    }
}

@MainActor
public final class SSTPVPNManager: ObservableObject {

    public let environment: SSTPEnvironment
    public let credentials: SSTPCredentialStore

    /// profileID ごとの状態。
    @Published public private(set) var statuses: [UUID: SSTPStatus] = [:]
    /// 直近の再取得の失敗（case 名ではなく NE の error 記述。秘密は含まない）。成功で nil に戻る。
    @Published public private(set) var lastRefreshError: String?

    private var managers: [UUID: [NETunnelProviderManager]] = [:]
    private var busy: Set<UUID> = []
    private var reloads = ReloadGenerations()
    /// init で 1 度だけ書き、deinit で 1 度だけ読む（他の時点では触れない）。
    nonisolated(unsafe) private var observer: NSObjectProtocol?
    nonisolated(unsafe) private var poller: Task<Void, Never>?

    /// - Parameter pollInterval: 状態の再取得の間隔。nil なら通知だけ（テストや省電力の用途）。
    public init(environment: SSTPEnvironment, pollInterval: Duration? = .seconds(1)) {
        self.environment = environment
        self.credentials = SSTPCredentialStore(environment: environment)
        observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateStatusesFromCache()
            }
        }
        if let pollInterval {
            poller = Task { [weak self] in
                // 手元の状態は毎 tick、構成一覧の読み直しは 15 tick に 1 回（OS 設定での変更を拾う）。
                var schedule = StatusPollSchedule(reloadEvery: 15)
                while !Task.isCancelled {
                    try? await Task.sleep(for: pollInterval)
                    guard let self else { return }
                    switch schedule.tick() {
                    case .readCache: self.updateStatusesFromCache()
                    case .reload: await self.refreshRecordingError()
                    }
                }
            }
        }
    }

    deinit {
        poller?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    public func status(for id: UUID) -> SSTPStatus {
        statuses[id] ?? .invalid
    }

    /// 手元の manager の状態だけを読む（構成一覧は読み直さない。NE に新しい接続を作らせない）。
    private func updateStatusesFromCache() {
        var states: [UUID: SSTPStatus] = [:]
        for (id, list) in managers where !list.isEmpty {
            let shown = list.first { SSTPStatus($0.connection.status).isActive } ?? list[0]
            states[id] = SSTPStatus(shown.connection.status)
        }
        if statuses != states { statuses = states }
    }

    /// ポーリングからの読み直し（失敗は lastRefreshError に残す）。
    private func refreshRecordingError() async {
        do {
            try await refresh()
            lastRefreshError = nil
        } catch {
            lastRefreshError = String(describing: error)
        }
    }

    /// この SDK（同じ provider bundle ID）の構成を読み直す。
    public func refresh() async throws {
        let generation = reloads.begin()
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        // await の間に新しい読み直しが先に採用されていたら、こちらの（古い）結果は捨てる。
        guard reloads.apply(generation) else { return }
        let entries = all.map { m -> SSTPManagerSelection.Entry in
            let proto = m.protocolConfiguration as? NETunnelProviderProtocol
            return .init(providerBundleIdentifier: proto?.providerBundleIdentifier,
                         providerConfiguration: proto?.providerConfiguration)
        }
        let groups = SSTPManagerSelection.group(entries, providerBundleIdentifier: environment.providerBundleIdentifier)
        var found: [UUID: [NETunnelProviderManager]] = [:]
        var states: [UUID: SSTPStatus] = [:]
        for (id, indices) in groups {
            let list = indices.map { all[$0] }
            found[id] = list
            // 重複があれば、動いているものを状態として見せる（無ければ先頭）。
            let shown = list.first { SSTPStatus($0.connection.status).isActive } ?? list[0]
            states[id] = SSTPStatus(shown.connection.status)
        }
        managers = found
        if statuses != states { statuses = states }
    }

    private func claim(_ id: UUID) throws {
        guard !busy.contains(id) else { throw SSTPManagerError.busy(id) }
        busy.insert(id)
    }

    /// 構成を NE に保存する。パスワードは先に `credentials.setPassword` で保存しておくこと。
    /// keychain 項目の username が構成と違えば `credentialUsernameMismatch`（パスワードを保存し直す）。
    /// 初回は OS の「VPN 構成の追加」許可ダイアログが出る。
    public func save(_ configuration: SSTPConfiguration) async throws {
        try claim(configuration.id)              // 最初の await より前に印を立てる
        defer { busy.remove(configuration.id) }
        let providerConfiguration = try configuration.providerConfiguration()
        let reference = try credentials.verifiedReference(for: configuration)
        try await refresh()
        let existing = managers[configuration.id] ?? []
        let keep = SSTPManagerSelection.keeper(existing.map { SSTPStatus($0.connection.status) })
        let manager = keep.map { existing[$0] } ?? NETunnelProviderManager()
        for (i, extra) in existing.enumerated() where i != keep { try await extra.removeFromPreferences() }
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = environment.providerBundleIdentifier
        proto.serverAddress = configuration.trimmedHost
        proto.username = nil
        proto.passwordReference = reference
        proto.providerConfiguration = providerConfiguration
        proto.disconnectOnSleep = false
        manager.protocolConfiguration = proto
        manager.localizedDescription = configuration.displayName.isEmpty
            ? environment.localizedDescription : configuration.displayName
        manager.isEnabled = true
        manager.isOnDemandEnabled = false
        try await manager.saveToPreferences()
        // 保存直後は読み直す（省くと startVPNTunnel が古い構成で失敗する。既存の実測）。
        try await manager.loadFromPreferences()
        // 保存は済んでいる。一覧の読み直しの失敗で「保存できない」と報告しない。
        await refreshRecordingError()
    }

    /// NE の構成（重複を含め全部）と keychain の項目を消す。
    public func remove(_ id: UUID) async throws {
        try claim(id)
        defer { busy.remove(id) }
        try await refresh()
        for manager in managers[id] ?? [] {
            try await manager.removeFromPreferences()
        }
        try credentials.removePassword(for: id)
        // 削除は済んでいる。一覧の読み直しの失敗で「削除できない」と報告しない。
        await refreshRecordingError()
    }

    /// 重複から使う 1 つ（動いているものを優先。save・状態表示と同じ規則）。
    private func chosenManager(for id: UUID) -> NETunnelProviderManager? {
        guard let list = managers[id],
              let i = SSTPManagerSelection.keeper(list.map { SSTPStatus($0.connection.status) }) else { return nil }
        return list[i]
    }

    public func connect(_ id: UUID) async throws {
        try await refresh()
        guard let manager = chosenManager(for: id) else { throw SSTPManagerError.notFound(id) }
        if !manager.isEnabled {
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        try manager.connection.startVPNTunnel()
        statuses[id] = SSTPStatus(manager.connection.status)
    }

    public func disconnect(_ id: UUID) async {
        try? await refresh()
        for manager in managers[id] ?? [] { manager.connection.stopVPNTunnel() }
    }

    /// 直近の切断理由（provider が `cancelTunnelWithError` に渡したもの）。
    public func lastDisconnectError(for id: UUID) async -> Error? {
        guard let connection = chosenManager(for: id)?.connection else { return nil }
        return await withCheckedContinuation { continuation in
            connection.fetchLastDisconnectError { error in continuation.resume(returning: error) }
        }
    }
}
