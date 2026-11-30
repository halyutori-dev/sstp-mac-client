// TunnelController.swift — NetworkExtension トンネルの単一の駆動点。
//
// ★ なぜ 1 箇所に集めるか: UI（ボタン）と CLI（`--ui-connect`）が**同じコード**を通る
//   ようにするため。私はボタンをクリックできないので、CLI で検証したことが UI の
//   検証にもなる形にしておかないと「配線したが動くか分からない」で終わる。
//
// ★ 状態観測は**毎秒 `loadAllFromPreferences()` で読み直す**。
//   実測で 2 回間違えた:
//     1. `manager` をローカル変数にした → 解放されて通知が来なくなった
//     2. `addObserver(..., object: session, ...)` と自分の connection で絞った →
//        NE は**別の `NEVPNConnection` インスタンス**で通知するので二度と来ない。
//        しかも自分が持つ connection の `.status` も更新されない
//   どちらも「対象は動いているのに観測器が沈黙する」最悪の壊れ方だった。
//   重いが、毎回取り直せば黙って壊れない。
//
// ★ production の credential lane は配布形態が 1 つに決める（`AppPackaging`）:
//   sysex 版は root 専用ファイル（rootFile）、appex 版は Data Protection キーチェーンの
//   永続参照（keychainReference）。旧 System キーチェーンと実機で成立しなかった
//   appSupplied 値は保存時に root-file へ明示移行し、接続中に別経路へ暗黙
//   fallback しない（どの経路が動いたかが曖昧になり、比較の記録にならない）。

import Foundation
@preconcurrency import NetworkExtension
import SSTPCore
import SSTPMacIdentity
import SSTPKeychain
import SSTPKit
import SSTPUI

/// 資格情報 lane の停止理由のうち、**別のレイヤが文字列で照合するもの**。
///
/// ★ なぜ 1 箇所に宣言するか: `TunnelController` が投げる文言と
///   `SessionCoordinator` が照合する文言が別々のリテラルだと、片方だけ直した
///   ときに「接続は失敗するのに編集シートが開かない」黙った壊れ方になる。
///   `CredentialLaneUIPinTests` がリテラルの単一宣言を固定している。
enum CredentialLaneMessages {

    /// keychainReference lane が選ばれているのに、この接続先の項目が
    /// Data Protection キーチェーンに無い。
    static let notStored = "パスワードが保存されていません"
}

@MainActor
final class TunnelController: ObservableObject {

    struct Endpoint: Sendable, Equatable {
        var host: String
        var port: Int
        var sni: String
        var username: String
        var auth: RequestedAuthMethod
        /// 経路の広さ。`all` は全通信をトンネルへ（DNS も奪う）。既定は VPN 内部レンジのみ。
        var routes: String
        /// どのプロファイルで張ったか。**構成に載せて NE に保持させる。**
        ///
        /// ★ なぜ id だけを載せ、自動再接続のフラグ自体は載せないか:
        ///   フラグを構成に写すと、利用者が編集しても構成側の古い値が残る（代理値）。
        ///   id だけを載せておけば、判断のたびにプロファイルから**その時点の値**を
        ///   読み直せる。拡張はこのキーを読まない（読む必要が無い）。
        var profileID: UUID?
        var credentialID: UUID? = nil
    }

    enum Failure: Error, CustomStringConvertible {
        case invalidEndpoint(String)
        case save(String)
        case start(String)
        /// ★ 「パスワードが保存されていません」。SC がこれを**型で**判別して編集シートを
        ///   開く（文言の部分一致に頼ると、文言の変更で「接続は失敗するのにシートが開かない」
        ///   黙った壊れ方になる）。description は従来の `.start(notStored)` と**完全に同じ**
        ///   （SC は `String(describing:)` を `FAILED …` としてラダーへ出すので、接頭辞を
        ///   落とすと画面の文言が変わる）。
        case credentialNotStored

        var description: String {
            switch self {
            case .invalidEndpoint(let s): return "接続先が不正: \(s)"
            case .save(let s): return "VPN 構成の保存に失敗: \(s)"
            case .start(let s): return "トンネルの開始に失敗: \(s)"
            case .credentialNotStored: return Failure.start(CredentialLaneMessages.notStored).description
            }
        }
    }

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var configuredRoutes: String = RoutePlan.Mode.vpnSubnet.rawValue
    /// ★ 拡張が**実際に utun へ載せた**アドレス。`nil` は「まだ知らない」。
    ///   ここに推測を入れてはならない（画面に出た範囲を利用者は確かめられない）。
    @Published private(set) var assignedAddress: String?
    /// 拡張が**実際に適用した**経路モード。構成に書いた値ではなく、適用された値。
    @Published private(set) var appliedRoutes: String?
    /// いま NE に保持されている構成が、どのプロファイルで張られたか。
    /// アプリを再起動してもトンネルが生きていれば、起動時の polling で読める。
    /// ただし使うのは自動再接続の判断（`SessionCoordinator.considerAutoReconnect`）で、
    /// それを呼ぶ同期は `startSession` からしか始まらないので、再起動後は
    /// 「接続」を押すまで落ちたトンネルをこの値に紐づけて扱うことはない。
    @Published private(set) var configuredProfileID: UUID?
    @Published private(set) var lastErrorText: String?

    /// 資格情報をどこから得るか。配布形態が 1 つに決める（sysex → rootFile、
    /// appex → keychainReference）。
    ///
    /// ★ M1 の実測で `systemKeychain` はこの Mac の全 OS ユーザーから読めることが
    ///   確定し、appSupplied の provider-message も実機で届かなかったため、
    ///   旧設定は起動時に `CredentialStrategyStore.migrateLegacyIfNeeded` が packaging の
    ///   既定へ移行する（計画 C C16。ここは読むだけ）。
    var credentialStrategy: CredentialStrategy { CredentialStrategyStore.current }
    /// 拡張への問い合わせが**どう転んだか**。検証用（届かない理由を推測しないため）。
    @Published private(set) var lastProviderQueryDetail: String?
    /// 失敗理由。macOS 13+ の `fetchLastDisconnectError` から埋める
    /// （V3 WP-C）。従来の provider-message 経路は拡張からアプリへ理由を渡す
    /// 経路が存在しないことを 3 通り実測で確認したが、これは NE が別に持つ
    /// 経路（`cancelTunnelWithError` / startTunnel completion）を読むだけなので
    /// 別の話。**実機で実際に届くかは未検証** — 届かなければ nil のままで、
    /// 従来の「理由を受け取れませんでした」が残る（悪化しない）。
    @Published private(set) var providerFailureReason: String?
    /// `providerFailureReason` と対になる分類 code。画面の文言だけでなく、
    /// 「691（認証拒否）なら資格情報ページを開く」という**挙動**の分岐に使うので、
    /// 文字列とは別に持つ（`SessionCoordinator.shouldOpenCredentialSheet`）。
    @Published private(set) var providerFailureCode: ProviderFailureCode?
    /// 直近の観測時刻（`loadAllFromPreferences` が成功した時刻）。現状これを読む UI は無い。
    @Published private(set) var lastPolledAt: Date?

    private var poll: Task<Void, Never>?
    /// ★ 計画 C C11 / §5 S10: `pollOnce` は `connect()`/`disconnect()` の末尾と 1 秒ループから
    ///   重なって走る。await で待っている古い呼び出しが、後から始まった呼び出しの結果を
    ///   古い観測で上書きしないよう、呼び出しごとに世代を進めて書き込み前に照合する。
    private var pollGeneration = 0

    /// 自分（`mine`）がまだ最新の `pollOnce` か。古ければ何も公開せずに戻る。
    nonisolated static func isLatestPoll(mine: Int, current: Int) -> Bool { mine == current }

    /// NE に保存する providerConfiguration（純粋関数。golden は TunnelControllerProviderConfigurationTests）。
    /// ★ ただの plist。資格情報や旧キーチェーンの service/reference を入れてはならない。
    ///   キーは SDK（SSTPProviderConfiguration）が唯一の正。
    /// ★ autoReconnect は書かない: macOS アプリはアプリ側（SessionCoordinator）で再接続する。
    nonisolated static func providerConfiguration(for endpoint: Endpoint,
                                                  lane: CredentialStrategy) -> [String: Any] {
        SSTPProviderConfiguration.dictionary(
            host: endpoint.host, port: endpoint.port, serverName: endpoint.sni,
            routing: [SSTPProviderConfiguration.routesKey: endpoint.routes],
            credentialLane: lane, profileID: endpoint.profileID,
            autoReconnect: nil)
    }

    static var tunnelBundleIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SSTPTunnelBundleIdentifier") as? String
            ?? TunnelBundle.identifier
    }

    // MARK: - 観測

    /// 毎秒読み直す。**通知に頼らない**（上のコメントの理由）。
    func startPolling(interval: Duration = .seconds(1)) {
        guard poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: interval)
            }
        }
    }

    func pollOnce() async {
        pollGeneration += 1
        let mine = pollGeneration
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            guard Self.isLatestPoll(mine: mine, current: pollGeneration) else { return }
            lastPolledAt = Date()
            guard let m = managers.first else {
                status = .invalid
                configuredProfileID = nil
                configuredRoutes = "（構成なし）"
                return
            }
            let previousStatus = status
            let newStatus = m.connection.status
            // ★ `.disconnected` へ遷移するときは、**status を公開する前に**切断理由を
            //   取り終える（WP-C self-audit 指摘 P1）。`SessionCoordinator.syncFromTunnel`
            //   は別の 1 秒ループで `tunnel.status` のエッジを一度きり消費するので、
            //   status を先に公開すると `fetchLastDisconnectError` の await 中に
            //   MainActor が再入し、理由 nil のままエッジが消費されて 691 の専用文言と
            //   資格情報から開く自動オープンが間欠的に不発になる。
            //   毎秒呼ぶのではなく遷移エッジで 1 回だけ（下のコメントも参照）。
            if previousStatus != .disconnected, newStatus == .disconnected {
                await observeProviderFailure(connection: m.connection)
                guard Self.isLatestPoll(mine: mine, current: pollGeneration) else { return }
            }
            status = newStatus
            if let proto = m.protocolConfiguration as? NETunnelProviderProtocol,
               let conf = proto.providerConfiguration {
                if let r = SSTPProviderConfiguration.routes(in: conf) { configuredRoutes = r }
                // ★ アプリを再起動してもここから読める（起動時の polling が拾う）。
                //   ただし自動再接続の判断が走るのは `startSession` 後の同期だけなので、
                //   再起動後は「接続」を押すまでこの値が使われることはない。
                configuredProfileID = SSTPProviderConfiguration.profileID(in: conf)
            }
            // ★ 接続済みの間だけ、拡張に「いま何が適用されているか」を問い合わせる。
            //   接続していない間は答えが無いので、前回の値を消す
            //   （消さないと、切断後も古いアドレスが画面に残る）。
            observeAssignedAddress()
            // ★ 切断理由の問い合わせは上（status 公開の前）で 1 回だけ行っている。
            //   毎秒呼ぶと NE への問い合わせが増えるだけでなく、次に切断するまで
            //   古い理由を何度も上書きし続けて「いつの理由か」が曖昧になる。
        } catch {
            // ★ 世代照合（`isLatestPoll`）をしない: 古い poll の失敗でも読み出しの失敗は事実で、
            //   `status` は書き換えない。SC は同じ文言を 1 回だけラダーへ出す（計画 C C10 / C11）。
            lastErrorText = "状態の読み出しに失敗: \(error.localizedDescription)"
        }
    }

    /// `.disconnected` への遷移を受けて、拡張が渡した最後の失敗理由を 1 回だけ読む
    /// （V3 WP-C）。`providerFailureReason` / `providerFailureCode` を埋める
    /// （見つからなければ両方 nil のまま = 従来の表示が残る）。
    private func observeProviderFailure(connection: NEVPNConnection) async {
        guard let error = await Self.fetchLastDisconnectError(connection) as NSError? else {
            return
        }
        // ★ 文言と分類の決定は ProviderFailurePresentation（純粋関数）へ
        //   委譲する。userInfo の任意文字列はここでも読まない。
        providerFailureCode = ProviderFailurePresentation.code(for: error)
        providerFailureReason = ProviderFailurePresentation.text(for: error)
    }

    private static func fetchLastDisconnectError(_ connection: NEVPNConnection) async -> Error? {
        await withCheckedContinuation { continuation in
            connection.fetchLastDisconnectError { error in
                continuation.resume(returning: error)
            }
        }
    }

    /// 払い出されたアドレスを**アプリが独立に観測する**。
    ///
    /// ★ 拡張の内部状態は実機配送が未証明なため、報告を待たず、utun に**実際に
    ///   載っている**アドレスを見る。共有 UserDefaults は root のコンテナに落ち、
    ///   拡張 sandbox からファイルを書けないことも確認済みで、独立観測の方が強い。
    ///
    /// どの utun が自分のものかは、接続開始前に取った一覧との差分で決める。
    /// 曖昧なら**入れない**（画面は「範囲不明」と言う）。
    private func observeAssignedAddress() {
        guard status == .connected else { return }
        let after = TunnelInterfaceWitness.current()
        // ★ 判定は SSTPCore の 1 箇所に集めてある（差分優先 → 代替）。
        //   ここで場合分けを書くと、テストできない側に方針が漏れる。
        guard let witness = TunnelInterfaceWitness.resolve(
            before: interfacesBeforeConnect, after: after,
            matchingMTU: TunnelInterfaceWitness.tunnelMTU) else {
            lastProviderQueryDetail = interfacesBeforeConnect == nil
                ? "基準なし かつ MTU 一致の候補が 1 つに決まらない（範囲不明）"
                : "新しく載った utun も MTU 一致の唯一の候補も特定できない（範囲不明）"
            return
        }
        assignedAddress = witness.address
        appliedRoutes = configuredRoutes
        lastProviderQueryDetail = "witness \(witness.name) addr=\(witness.address) "
            + "mtu=\(witness.mtu) 基準=\(interfacesBeforeConnect == nil ? "なし" : "あり")"
    }

    /// 接続を始める**直前**のインターフェース一覧。差分の基準。
    private var interfacesBeforeConnect: [IPv4Interface]?

    /// 接続の開始時に呼ぶ。前回の観測を捨て、基準を取り直す。
    func clearProviderStatus() {
        assignedAddress = nil
        appliedRoutes = nil
        providerFailureReason = nil
        providerFailureCode = nil
        lastProviderQueryDetail = nil
        interfacesBeforeConnect = TunnelInterfaceWitness.current()
    }

    // MARK: - 接続

    /// 構成を書いてトンネルを開始する。資格情報の経路は設定から一度だけ捕捉する。
    /// 呼び出し側が捕捉済みの値を渡した場合は、ログと開始要求の経路を一致させる。
    func connect(_ endpoint: Endpoint,
                 credentialStrategy: CredentialStrategy? = nil) async throws {
        guard !endpoint.host.isEmpty else { throw Failure.invalidEndpoint("ホストが空") }
        guard !endpoint.username.isEmpty || endpoint.credentialID != nil else { throw Failure.invalidEndpoint("ユーザー名が空") }
        guard (1...65535).contains(endpoint.port) else {
            throw Failure.invalidEndpoint("ポート \(endpoint.port)")
        }
        guard RoutePlan.Mode(rawValue: endpoint.routes) != nil else {
            throw Failure.invalidEndpoint("routes=\(endpoint.routes)")
        }
        // Capture once. Preferences and provider startup must describe the same lane;
        // a mutable setting must not be read again after saving the configuration.
        let selectedStrategy = credentialStrategy ?? self.credentialStrategy
        guard CredentialStrategy.availableCases.contains(selectedStrategy) else {
            throw Failure.start("資格情報経路は root-file / keychain-reference のみ有効です")
        }

        let managers: [NETunnelProviderManager]
        do {
            managers = try await NETunnelProviderManager.loadAllFromPreferences()
        } catch {
            throw Failure.save("既存構成の読み出し: \(error.localizedDescription)")
        }
        let manager = managers.first ?? NETunnelProviderManager()

        // ★ 既存の protocolConfiguration を引き継ぐ。作り直すと、別経路で入れた
        //   passwordReference のような項目を黙って消してしまう。
        let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
            ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Self.tunnelBundleIdentifier
        proto.serverAddress = endpoint.host
        proto.username = selectedStrategy == .keychainReference ? nil : endpoint.username
        // ★ `passwordReference` を載せるのは keychainReference lane のときだけ。
        //   代入は「nil 1 箇所 + 永続参照 1 箇所」の 2 箇所に限る（§2.6）。
        //   3 箇所目を足すと「どの lane でも参照が載る」経路になりうるので、
        //   `CredentialPathPinTests.testPasswordReferenceIsSetOnlyForTheKeychainReferenceLane`
        //   が個数と位置を固定している。
        if selectedStrategy == .keychainReference {
            // 参照はアプリが保存した項目からしか作らない。取れなければ**止まる** —
            // 経路間フォールバックは書かない（どの経路が動いたか曖昧になる）。
            guard let profileID = endpoint.profileID else {
                throw Failure.credentialNotStored
            }
            let stored: Data?
            do {
                stored = try KeychainCredentialStore.persistentReference(
                    profileID: ConnectionProfile.credentialAccount(credentialID: endpoint.credentialID,
                                                                   id: profileID),
                    scope: .production)
            } catch {
                // 値はログに出さない。`KeychainCredentialError` は status と長さだけ。
                throw Failure.start("キーチェーンを読み出せませんでした: \(error)")
            }
            guard let stored else { throw Failure.credentialNotStored }
            proto.passwordReference = stored
        } else {
            // No credential-bearing NetworkExtension field is used.  In
            // particular, clear a legacy persistent reference even if an old
            // configuration selected the retired system-keychain lane.
            proto.passwordReference = nil
        }
        // ★ providerConfiguration は ただの plist。資格情報や旧キーチェーンの
        //   service/reference を入れてはならない。キーは SDK（SSTPProviderConfiguration）が唯一の正。
        // ★ 資格情報の経路は capture 済みの値（接続中に再読しない）。
        // ★ autoReconnect は書かない: macOS アプリはアプリ側（SessionCoordinator）で再接続する。
        proto.providerConfiguration = Self.providerConfiguration(for: endpoint, lane: selectedStrategy)

        manager.protocolConfiguration = proto
        manager.localizedDescription = "SSTP Client"
        manager.isEnabled = true
        // on-demand は入れない。人が明示的に起動したときだけ動く。
        manager.isOnDemandEnabled = false

        // ★ 計画 C C8 / §5 S21a: 中止された開始は構成を書かずに戻る。下の do/catch の中に
        //   置くと `Failure.save` に包まれ、呼び出し側が中止と読めなくなる。
        try Task.checkCancellation()
        do {
            try await manager.saveToPreferences()
            // ★ save の直後は再ロードが必要。省くと startVPNTunnel が
            //   configurationInvalid で落ちる（NE の作法）。
            try await manager.loadFromPreferences()
        } catch {
            throw Failure.save(error.localizedDescription)
        }
        // ★ 保存待ちの間に中止されたら、トンネルを張らずに戻る（張ってから止めると、
        //   その停止が後から始まった新しい接続を切りうる）。utun の基準も取り直さない。
        try Task.checkCancellation()

        // ★ **開始の直前**に基準を取る。ここより後で取ると自分の utun が
        //   「前からあった」側に入り、永久に特定できなくなる。
        interfacesBeforeConnect = TunnelInterfaceWitness.current()
        do {
            try manager.connection.startVPNTunnel()
        } catch {
            // ★ 計画 C C11 / §5 S17: この do は startVPNTunnel() だけを囲む。throw したなら
            //   トンネルは始まっていないので、止める NE 呼び出しは要らない。
            throw Failure.start(error.localizedDescription)
        }
        configuredRoutes = endpoint.routes
        configuredProfileID = endpoint.profileID
        await pollOnce()
    }

    func disconnect() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            managers.first?.connection.stopVPNTunnel()
        } catch {
            lastErrorText = "切断要求に失敗: \(error.localizedDescription)"
        }
        await pollOnce()
    }

    // MARK: - 契約への写像

    /// ★ `routed`（この Mac の通信がトンネルを通るか）は **`routes == "all"` のときだけ true**。
    ///   `vpn-subnet` では VPN 内部レンジしか通らないので、見出しで「接続済み」と
    ///   言い切ると過大主張になる。詳細行に実際の経路モードを出す。
    var isRouted: Bool { status == .connected && configuredRoutes == RoutePlan.Mode.all.rawValue }

    /// 画面に出す経路の範囲。**拡張が適用した実測値**から組む。
    /// アドレスが未知なら `subnet(cidr: 範囲不明)` になる — 適当な CIDR を出さない。
    var routeScope: RouteScope {
        RouteScope(mode: appliedRoutes ?? configuredRoutes, assignedAddress: assignedAddress)
    }

    var statusText: String {
        switch status {
        case .invalid: return "構成なし"
        case .disconnected: return "未接続"
        case .connecting: return "接続中"
        case .connected: return "接続済み"
        case .reasserting: return "再確立中"
        case .disconnecting: return "切断中"
        @unknown default: return "不明(\(status.rawValue))"
        }
    }
}

/// `SessionCoordinator` の継ぎ目（計画 B WP10）。
extension TunnelController: TunnelDriving {
    /// ★ 既定引数付きの `startPolling(interval:)` は引数 0 個の要求を満たさないので、
    ///   同じ呼び出しを引数 0 個で受ける（間隔は既定値と同じ 1 秒）。
    func startPolling() { startPolling(interval: .seconds(1)) }
}
