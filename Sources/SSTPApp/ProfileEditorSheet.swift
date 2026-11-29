// ProfileEditorSheet.swift — 接続先（プロファイル）の登録・編集シート。
//
// 要件（2026-08-29、利用者）:
//   * ホスト・ポート・ユーザー・認証名を 1 つのプロファイルとして保存する。
//   * 画面（一覧）に出すのは **接続名と接続先だけ**。ホストと SNI を両方並べない。
//     ⇒ SNI はここ（編集シート）の「詳細」にだけ置く。IP 直打ちのときしか要らない。
//   * 資格情報の経路を常設の説明文で固定せず、**プロファイルを登録するときに
//     選択中の経路をダイアログで確認する**。
//     ⇒ このシートは 2 ページ構成。保存を押すと資格情報の確認ページへ進み、
//       そこで確認してから初めて保存が確定する。
//
// ★ 通常の rootFile 経路ではパスワードをこのシートで受け取らない。Gate A を
//   明示的に選び、Agent が有効な場合だけ SecureField から Agent へ保存する。

import AppKit
import SSTPCore
import SSTPCredentialAgentSupport
import SwiftUI

/// 編集中の下書き。`TextField` は文字列しか扱えないので、ポートも文字列で持ち、
/// 保存時に `ConnectionProfile.make` の検査を通す（検査は 1 箇所だけ）。
struct ProfileDraft: Identifiable {
    let id: UUID
    var isNew: Bool
    var name: String
    var host: String
    var port: String
    var sni: String
    var username: String
    /// 切れたときに自動で張り直すか。**接続先ごと**の設定。
    var autoReconnect: Bool

    static func new() -> ProfileDraft {
        ProfileDraft(id: UUID(), isNew: true, name: "", host: "",
                     port: String(ConnectionProfile.defaultPort), sni: "", username: "",
                     autoReconnect: false)
    }

    init(id: UUID, isNew: Bool, name: String, host: String,
         port: String, sni: String, username: String, autoReconnect: Bool) {
        self.id = id
        self.isNew = isNew
        self.name = name
        self.host = host
        self.port = port
        self.sni = sni
        self.username = username
        self.autoReconnect = autoReconnect
    }

    init(editing profile: ConnectionProfile) {
        self.init(id: profile.id, isNew: false, name: profile.name, host: profile.host,
                  port: String(profile.port), sni: profile.sni, username: profile.username,
                  autoReconnect: profile.autoReconnect)
    }

    /// 検査を通した値。**ここを通らない値は保存されない。**
    func validated() throws -> ConnectionProfile {
        let trimmed = port.trimmingCharacters(in: .whitespaces)
        guard let number = Int(trimmed) else {
            throw ProfileError.portOutOfRange(-1)
        }
        return try ConnectionProfile.make(id: id, name: name, host: host,
                                          port: number, sni: sni, username: username,
                                          autoReconnect: autoReconnect)
    }
}

struct ProfileEditorSheet: View {

    @Binding var draft: ProfileDraft?
    /// 確認まで通った値を受け取る。保存の失敗理由は呼び出し側が表示する。
    let onCommit: (ConnectionProfile) -> Void
    @ObservedObject var tunnel: TunnelController
    @ObservedObject var credentialAgent: CredentialAgentRegistration
    @ObservedObject var credentialAgentClient: CredentialAgentClient
    @ObservedObject var credentialBroker: CredentialBrokerRegistration

    /// 検証用に**最初に出すページ**を指定できる。既定は 1 ページ目。
    ///
    /// ★ なぜ要るか: 実装者は UI をクリックできない（Accessibility 権限が無い）。
    ///   「保存を押したら資格情報の確認が出る」を目で確かめる手段が無いと、
    ///   2 ページ目は**一度も見られないまま出荷される**。だから CLI から開ける穴を
    ///   1 つ空けてある（`--ui-sheet-credential`）。製品の操作面は増えない。
    var initialPage: Page = .form

    enum Page { case form, credential }

    @State private var page: Page = .form
    @State private var showAdvanced = false
    @State private var error: String?
    @State private var pending: ConnectionProfile?
    @State private var copied = false
    @State private var credentialSecret = ""
    @State private var credentialStatus: CredentialAgentXPCResult?
    @State private var credentialReference: Data?
    @State private var credentialMessage: String?
    @State private var credentialBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let draft {
                switch page {
                case .form:       form(draft)
                case .credential: credentialConfirmation(pending)
                }
            }
        }
        .frame(width: 460)
        .onAppear {
            page = initialPage
            // 2 ページ目から始めるときは、検査を通した値を先に用意しておく
            // （用意しないとコマンドのユーザー名が空欄になり、見ても意味が無い）。
            if initialPage == .credential, let d = draft {
                pending = try? d.validated()
            }
        }
        .task {
            await refreshCredentialStatusIfReady()
        }
        .onDisappear {
            credentialSecret = ""
            credentialReference = nil
        }
        .onChange(of: draft?.id) { _, _ in
            // 別のプロファイルを開いたら 1 ページ目から。前回の理由も消す。
            page = .form
            error = nil
            pending = nil
            copied = false
            credentialSecret = ""
            credentialStatus = nil
            credentialReference = nil
            credentialMessage = nil
        }
    }

    // MARK: - 1 ページ目: プロファイル本体

    @ViewBuilder
    private func form(_ current: ProfileDraft) -> some View {
        let binding = Binding<ProfileDraft>(
            get: { draft ?? current },
            set: { draft = $0 })

        VStack(alignment: .leading, spacing: 14) {
            Text(current.isNew ? "接続先を追加" : "接続先を編集")
                .font(.headline)

            VStack(alignment: .leading, spacing: 10) {
                labelled("接続名") {
                    TextField("例: 社内 VPN", text: binding.name)
                }
                labelled("接続先") {
                    TextField("ホスト名または IP", text: binding.host)
                }
                labelled("ポート") {
                    TextField(String(ConnectionProfile.defaultPort), text: binding.port)
                        .frame(width: 90)
                }
                labelled("ユーザー") {
                    TextField("ユーザー名", text: binding.username)
                }
                labelled("認証") {
                    // 受理される値が 1 つしかないので選択肢にしない。
                    // 増えたら `RequestedAuthMethod.allCases` を並べる Picker にする。
                    Text(RequestedAuthMethod.msChapV2.displayName)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                labelled("自動再接続") {
                    Toggle("切れたら自動で張り直す", isOn: binding.autoReconnect)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            DisclosureGroup("詳細", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    labelled("SNI") {
                        TextField("空欄なら接続先の名前を使用", text: binding.sni)
                    }
                    Text("接続先に IP を入れたときだけ指定します"
                         + "（TLS の証明書はこの名前で検証されます）。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 6)
            }
            .font(.callout)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                Button("キャンセル") { draft = nil }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("次へ") { advance(binding.wrappedValue) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
    }

    private func advance(_ current: ProfileDraft) {
        do {
            pending = try current.validated()
            error = nil
            page = .credential
        } catch {
            // 何が悪いのかを名指しする。「保存できません」だけでは直せない。
            self.error = "\(error)"
        }
    }

    // MARK: - 2 ページ目: 資格情報の確認（要件どおりダイアログで一度だけ確認する）

    @ViewBuilder
    private func credentialConfirmation(_ profile: ConnectionProfile?) -> some View {
        let strategy = CredentialStrategyStore.current

        VStack(alignment: .leading, spacing: 14) {
            Label("資格情報の登録が必要です", systemImage: "key.fill")
                .font(.headline)

            // ★ Markdown 記法（**強調** / `コード`）を書いてはならない。
            //   SwiftUI の `Text` が Markdown を解釈するのは**コンパイル時の文字列
            //   リテラル**のときだけで、`+` で連結した実行時の String では
            //   記号がそのまま描かれる（実測: 画面に `**System キーチェーン**` と出た）。
            Text(CredentialSetupInstructions.explanation(for: strategy))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            gateASection(profile)

            Divider()

            Text("ターミナルで次を実行してください。パスワードは対話で聞かれるので、"
                 + "コマンド履歴にもプロセス一覧にも残りません。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 8) {
                Text(CredentialSetupInstructions.command(
                    for: strategy, profile: profile, toolPath: CredentialToolLocation.displayPath))
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(Color.primary.opacity(0.06)))
                Button(copied ? "コピーしました" : "コピー") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        CredentialSetupInstructions.command(
                            for: strategy, profile: profile, toolPath: CredentialToolLocation.displayPath),
                        forType: .string)
                    copied = true
                }
                .disabled(profile == nil)
            }

            if !CredentialToolLocation.isBesideTheApp {
                // ★ 嘘をつかない: このパスは**この App の隣には無い**。
                //   `sstpcred` は製品バンドルに入れない方針なので、リポジトリから使う。
                Text("sstpcred は製品バンドルに含めていません（root で動く管理ツールなので"
                     + "配布物に混ぜない方針）。上のコマンドはリポジトリのルートで実行してください。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                Button("戻る") { page = .form }
                Spacer()
                Button(draft?.isNew == true ? "この接続先を保存" : "変更を保存") {
                    if let profile { onCommit(profile) }
                    draft = nil
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(profile == nil)
            }
        }
        .padding(20)
    }

    @ViewBuilder
    private func gateASection(_ profile: ConnectionProfile?) -> some View {
        let state = CredentialAgentGateAUIState.resolve(
            registration: credentialAgent.state,
            availability: credentialAgentClient.availability)
        VStack(alignment: .leading, spacing: 8) {
            Text("Gate A 資格情報（明示実験）").font(.headline)
            Text("通常の接続は rootFile のままです。ここで保存した項目は、明示的なGate A測定でだけ使用します。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let profile {
                SecureField("パスワード", text: $credentialSecret)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!state.canOperate || credentialBusy)
                HStack(spacing: 8) {
                    Button("Agentへ保存 / 更新") { saveCredential(profile) }
                        .disabled(!state.canOperate || credentialSecret.isEmpty || credentialBusy)
                    Button("Agent項目を削除") { deleteCredential(profile) }
                        .disabled(!state.canOperate || credentialBusy || credentialStatus != .available)
                    Spacer()
                }
                if let status = credentialStatus {
                    Label(statusText(status), systemImage: statusSymbol(status))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let credentialMessage {
                    Text(credentialMessage)
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Gate A構成で起動して測定") { startGateA(profile) }
                    .disabled(!state.canOperate || credentialBusy || credentialReference == nil)
                Button("Gate B構成で起動して測定") { startGateB(profile) }
                    .disabled(credentialAgent.state != .enabled
                              || credentialBroker.state != .enabled || credentialBusy)
                if credentialAgent.state != .enabled || credentialBroker.state != .enabled {
                    Text("Gate Bは設定画面でAgentとBrokerを登録してから測定できます。")
                        .font(.footnote).foregroundStyle(.orange)
                }
            } else {
                Text("プロファイルを確認できないため操作できません。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !state.canOperate {
                Text(gateAUnavailableReason(state))
                    .font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
    }

    private func refreshCredentialStatusIfReady() async {
        guard credentialAgent.state == .enabled else {
            credentialAgentClient.markNotConnected()
            return
        }
        if credentialAgentClient.availability != .available {
            await credentialAgentClient.refreshAvailability()
        }
        // The sheet intentionally drops the reference when it disappears.
        // Re-derive the profile from the still-present draft so reopening the
        // GUI restores the reference privately through the Agent status reply.
        // The reference never enters SwiftUI text, UserDefaults, or logs.
        guard let profile = pending ?? draft.flatMap({ try? $0.validated() }),
              credentialAgentClient.availability == .available else { return }
        do {
            let (status, reference) = try await credentialAgentClient.statusWithReference(
                profileID: profile.id)
            credentialStatus = status
            credentialReference = status == .available ? reference : nil
        } catch {
            credentialStatus = nil
        }
    }

    private func saveCredential(_ profile: ConnectionProfile) {
        let entered = credentialSecret
        credentialSecret = ""
        credentialMessage = nil
        credentialBusy = true
        Task { @MainActor in
            var bytes = Array(entered.utf8)
            defer { bytes.zeroize() }
            do {
                credentialReference = try await credentialAgentClient.save(
                    profileID: profile.id, secret: bytes)
                credentialStatus = .available
                credentialMessage = "Credential Agentへ保存しました。"
            } catch {
                credentialReference = nil
                credentialStatus = nil
                credentialMessage = "Credential Agentへ保存できませんでした。"
            }
            credentialBusy = false
        }
    }

    private func deleteCredential(_ profile: ConnectionProfile) {
        credentialMessage = nil
        credentialBusy = true
        Task { @MainActor in
            do {
                try await credentialAgentClient.delete(profileID: profile.id)
                credentialReference = nil
                credentialStatus = .missing
                credentialMessage = "Credential Agentの項目を削除しました。"
            } catch {
                credentialMessage = "Credential Agentの項目を削除できませんでした。"
            }
            credentialBusy = false
        }
    }

    private func startGateA(_ profile: ConnectionProfile) {
        guard let reference = credentialReference else { return }
        credentialMessage = nil
        credentialBusy = true
        let endpoint = TunnelController.Endpoint(
            host: profile.host, port: profile.port, sni: profile.sni,
            username: profile.username, auth: profile.auth,
            routes: "vpn-subnet", profileID: profile.id)
        Task { @MainActor in
            do {
                try await tunnel.startGateAProbe(endpoint, persistentReference: reference)
                credentialMessage = "Gate A測定を開始しました。結果は拡張の安全な分類ログで確認します。"
            } catch {
                credentialMessage = "Gate A測定を開始できませんでした。"
            }
            credentialBusy = false
        }
    }

    private func startGateB(_ profile: ConnectionProfile) {
        credentialMessage = nil
        credentialBusy = true
        let endpoint = TunnelController.Endpoint(
            host: profile.host, port: profile.port, sni: profile.sni,
            username: profile.username, auth: profile.auth,
            routes: "vpn-subnet", profileID: profile.id)
        Task { @MainActor in
            do {
                try await tunnel.startGateBProbe(endpoint)
                credentialMessage = "Gate B測定を開始しました。結果は拡張の安全な分類ログで確認します。"
            } catch {
                credentialMessage = "Gate B測定を開始できませんでした。"
            }
            credentialBusy = false
        }
    }

    private func statusText(_ status: CredentialAgentXPCResult) -> String {
        switch status {
        case .available: return "保存済み・参照を取得しました"
        case .missing: return "保存項目なし"
        case .locked: return "Macのロック解除後に再試行してください"
        case .permissionDenied: return "Credential Agentの権限を確認してください"
        case .securityServiceUnavailable: return "Keychainサービスが利用できません"
        case .unsupportedConfiguration: return "Credential Agentの構成が未対応です"
        case .invalidProfile: return "プロファイル識別子が不正です"
        case .emptySecret: return "パスワードを入力してください"
        case .secretTooLarge: return "パスワードが許容サイズを超えています"
        case .conflict: return "保存項目が競合しました"
        case .deleted: return "削除済み"
        case .internalFailure: return "Credential Agentで処理できませんでした"
        }
    }

    private func statusSymbol(_ status: CredentialAgentXPCResult) -> String {
        status == .available ? "checkmark.circle" : "exclamationmark.triangle"
    }

    private func gateAUnavailableReason(_ state: CredentialAgentGateAUIState) -> String {
        switch state {
        case .ready: return ""
        case .registrationRequired: return "Agentを登録し、状態が有効になってから使用できます。"
        case .approvalRequired: return "System SettingsでAgentを承認してから使用できます。"
        case .xpcUnavailable: return "Agent XPCが利用可能になってから使用できます。"
        }
    }

    // MARK: - 部品

    private func labelled<Content: View>(_ title: String,
                                         @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.callout).foregroundStyle(.secondary)
                .frame(width: 72, alignment: .trailing)
            content()
            Spacer(minLength: 0)
        }
    }
}

/// 資格情報の登録案内を、確認ページと接続ログで同じ選択から組み立てる。
///
/// パスワードそのものはここへ渡さない。表示するコマンドはどの経路でも秘密を
/// argv に含めず、ユーザー名は POSIX shell の単一引用符で囲む。
enum CredentialSetupInstructions {

    static func explanation(for strategy: CredentialStrategy) -> String {
        switch strategy {
        case .systemKeychain:
            return "System キーチェーン経路は無効です。root 専用ファイルを使用してください。"
        case .rootFile:
            return "パスワードは root 専用の 0600 ファイルに置きます（この接続先に対して一度だけ）。"
                + "トンネルを動かすシステム拡張が読み取ります。保存時の暗号化はなく、FileVault が"
                + "ディスク全体を守ります。"
        case .appSupplied:
            return "接続時のアプリからの資格情報受け渡しは v22 では無効です。"
        }
    }

    static func logLine(for strategy: CredentialStrategy) -> String {
        switch strategy {
        case .systemKeychain:
            return "System キーチェーン経路は無効です。"
        case .rootFile:
            return "資格情報は root 専用ファイルから拡張が読みます。"
        case .appSupplied:
            return "接続時のアプリからの資格情報受け渡しは v22 では無効です。"
        }
    }

    static func command(for strategy: CredentialStrategy,
                        profile: ConnectionProfile?,
                        toolPath: String) -> String {
        let username = shellQuote(profile?.username ?? "")
        switch strategy {
        case .systemKeychain:
            return "（無効な資格情報経路）"
        case .rootFile:
            return "sudo \(safeExecutable(toolPath)) --install-file --user \(username)"
        case .appSupplied:
            return "（v22では無効な資格情報経路）"
        }
    }

    /// POSIX shell の単一引用符。`'` は引用を閉じ、エスケープして再開する。
    /// 改行や shell メタ文字を含むユーザー名も、1 個の引数として解釈される。
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func safeExecutable(_ value: String) -> String {
        safeWord(value) ? value : shellQuote(value)
    }

    private static func safeWord(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x2D, 0x2E, 0x2F, 0x30...0x39, 0x41...0x5A, 0x5F, 0x61...0x7A:
                return true
            default:
                return false
            }
        }
    }
}

/// `sstpcred` の在り処。
///
/// ★ 製品バンドルには**入れない**（root で動く管理ツールを配布物に混ぜない方針。
///   `scripts/build-app.sh` が「バンドル内に sstpcred が 0 件」を検査している）。
///   なので画面に出すパスは推測になりうる。推測を断定形で出さないために、
///   **App の隣に実物があるかを実際に見て**、あればその絶対パスを出す
///   （`build/` から起動している開発時のレイアウトではこれが当たる）。
enum CredentialToolLocation {

    private static let toolName = "sstpcred"

    /// App の隣（`build/SSTP Client.app` の隣 = `build/sstpcred`）に実物があるか。
    static var besideTheApp: URL? {
        let sibling = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent(toolName)
        return FileManager.default.isExecutableFile(atPath: sibling.path) ? sibling : nil
    }

    static var isBesideTheApp: Bool { besideTheApp != nil }

    /// 画面に出す形。実物が見つかればその絶対パス、見つからなければリポジトリ相対。
    static var displayPath: String {
        besideTheApp?.path ?? "./build/\(toolName)"
    }
}

private extension Array where Element == UInt8 {
    mutating func zeroize() {
        for index in indices { self[index] = 0 }
    }
}
