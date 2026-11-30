// ProfileEditorSheet.swift — 接続先（プロファイル）の登録・編集シート。
//
// 要件（2026-08-29、利用者）:
//   * ホスト・ポート・ユーザー・認証名を 1 つのプロファイルとして保存する。
//   * 画面（一覧）に出すのは **接続名と接続先だけ**。ホストと SNI を両方並べない。
//     ⇒ SNI はここ（編集シート）の「詳細」にだけ置く。IP 直打ちのときしか要らない。
//   * 資格情報の経路を常設の説明文で固定せず、**プロファイルを登録するときに
//     選択中の経路をダイアログで確認する**。
//     ⇒ 資格情報の入力面（と経路の説明）はこのシートの**ユーザーの欄のすぐ下**にある。
//       以前は 2 ページ構成（「次へ」で資格情報の確認ページへ進む）だったが、利用者の判断で
//       1 ページにした（2026-11-30: パスワードを変える画面が見つからない。ページを分ける利点が無い）。
//
// ★ パスワードを**この画面で受け取るのは keychainReference lane のときだけ**
//   （計画 A §2.6）。rootFile lane は root 専用ファイルが唯一の入り口なので、
//   ここに入力欄を出すと「置き場所の無い秘密」を打たせることになる。
//   ⇒ 資格情報の入力面（`credentialSection`）は lane で分岐し、`SecureField` は
//     keychainReference の側だけに置く（`CredentialLaneUIPinTests` が構造を固定している）。
//
// ★ 入力した秘密の扱い（§0 の規律）:
//   `SecureField` は `String` しか扱えないので、`@State` に一度は載る。だから
//     1. 保存の直前に `[UInt8]` のバッファへ写す
//     2. `@State` の文字列は**その場で空へ戻す**
//     3. バッファは `KeychainCredentialStore.store(secret: &…)` に inout で渡し、
//        戻ってから明示的にゼロ消去する
//   の 3 段で寿命を最短にする。値はログにも文字列補間にも載せない。

import AppKit
import SSTPCore
import SSTPKeychain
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
    var credentialID: UUID? = nil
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
        credentialID = profile.credentialID
    }

    /// 検査を通した値。**ここを通らない値は保存されない。**
    func validated() throws -> ConnectionProfile {
        let trimmed = port.trimmingCharacters(in: .whitespaces)
        guard let number = Int(trimmed) else {
            throw ProfileError.portOutOfRange(-1)
        }
        return try ConnectionProfile.make(id: id, name: name, host: host,
                                          port: number, sni: sni, username: username,
                                          autoReconnect: autoReconnect, credentialID: credentialID)
    }
}

struct ProfileEditorSheet: View {

    @Binding var draft: ProfileDraft?
    /// 確認まで通った値を受け取る。**保存が失敗したら throw する**（戻り値が `Void` だと
    /// 失敗が見えず、失敗したプロファイルの id でキーチェーンへ保存してしまう＝
    /// 再起動後に profile が消えて本物の秘密を持つ孤児項目が残る）。
    let onCommit: (ConnectionProfile) throws -> Void

    /// 世代交代の各段を**ディスクへ**記録する口（V3 WP-A）。
    ///
    /// ★ 既定値を置かない: 既定を no-op にすると、配線を忘れた呼び出し元が
    ///   「記録の無い保存」を静かに作れる（＝障害後に復旧できない状態へ戻る）。
    let journal: CredentialJournalWriting

    /// 開き方。`.credential` は「資格情報を直すために開く」（パスワードが保存されていない・
    /// 認証が拒否された・設定画面の「パスワードを再入力」）で、パスワード欄に焦点を置いて開く。
    /// 画面は 1 ページなので、どちらでも同じ内容を出す。
    /// （検証用の CLI フラグ `--ui-sheet-credential` もこの指定を使う）
    var initialPage: Page = .form

    enum Page { case form, credential }

    @State private var showAdvanced = false
    @State private var error: String?
    @State private var copied = false
    @FocusState private var passwordFocused: Bool
    /// 開いた時点の接続先（新規なら nil）。資格情報の表示・削除はこれを使う。
    /// ★ 入力中の値（どこかの欄が空・不正だと検査に通らず nil）から作ると、保存済みの
    ///   新形式の項目に「旧形式の保存です」と出たり、削除ボタンが押せなくなったりする。
    ///   資格情報の項目の鍵（id / credentialID）は編集中に変わらないので、これで足りる。
    @State private var identity: ConnectionProfile?

    // MARK: keychainReference lane の入力状態

    /// `SecureField` の受け皿。**保存の直後に必ず `""` へ戻す**（上の 3 段）。
    @State private var password = ""
    @StateObject private var editor = SecureProfileEditorSession()
    @State private var credentialError: String?
    private var hasStoredPassword: Bool { editor.availability == .present }
    private var storedPasswordUnverified: Bool { editor.availability == .unverified }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let draft {
                form(draft)
            }
        }
        .frame(width: 460)
        .onAppear { beginEditor(at: initialPage) }
        // ★ F7-05(a): `.form` を直書きすると、提示中のシートが別の接続先へ
        //   差し替わったときに `startingAt: .credential` の指定が捨てられる
        //   （「パスワードが保存されていません」で資格情報ページを開き直す経路が
        //   通常の開き方に落ちる）。要求は `initialPage` が持っている。
        .onChange(of: draft?.id) { _, _ in beginEditor(at: initialPage) }
    }

    private func beginEditor(at initial: Page) {
        guard editor.begin(draft: &draft, packaging: AppPackaging.current) else { return }
        password = ""
        error = nil
        credentialError = nil
        copied = false
        identity = try? draft?.validated()
        refreshStoredPasswordFlag(identity, strategy: editor.strategy)
        // macOS のシートは表示直後に最初の応答者を決め直すので、焦点は次の周回で置く。
        DispatchQueue.main.async { passwordFocused = initial == .credential }
    }

    // MARK: - 編集画面（1 ページ）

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
                // ★ 資格情報の入力面はユーザーの欄のすぐ下（lane で分岐）。表示は開いた時点の
                //   接続先から、案内のコマンドは入力中のユーザー名から作る。
                credentialSection(identity, username: current.username)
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
            if let credentialError = editor.error ?? credentialError {
                Label(credentialError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                Button(editor.mustReopen ? "閉じる" : "キャンセル") { draft = nil }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(current.isNew ? "この接続先を保存" : "変更を保存") {
                    save(binding.wrappedValue)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                // 入力の不正では無効にしない（押すと何が悪いかを名指しする）。
                .disabled(editor.mustReopen)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
    }

    /// 保存ボタン。検査を通した値だけを保存へ渡す（何が悪いのかは名指しする）。
    private func save(_ current: ProfileDraft) {
        do {
            let profile = try current.validated()
            error = nil
            commit(profile, strategy: editor.strategy)
        } catch {
            // 何が悪いのかを名指しする。「保存できません」だけでは直せない。
            // 1 ページなので、前回の保存失敗の文言を横に残さない。
            credentialError = nil
            self.error = "\(error)"
        }
    }

    // MARK: - 資格情報の入力面（ユーザーの欄のすぐ下）

    @ViewBuilder
    private func credentialSection(_ profile: ConnectionProfile?, username: String) -> some View {
        // ★ WP18: lane は編集セッションが 1 回だけ解決した値。`body` の評価ごとに
        //   コンテナのファイルを読み直さない。
        let strategy = editor.strategy
        // ★ lane で分岐する。`SecureField` は keychainReference の腕だけに置く
        //   （rootFile lane では打った秘密を置く場所が無い）。
        switch strategy {
        case .keychainReference:
            keychainReferenceFields(profile)
        case .rootFile, .systemKeychain, .appSupplied:
            terminalInstructions(username: username.trimmingCharacters(in: .whitespacesAndNewlines))
                .padding(.leading, 82)
        }
        // ★ Markdown 記法（**強調** / `コード`）を書いてはならない。
        //   SwiftUI の `Text` が Markdown を解釈するのは**コンパイル時の文字列
        //   リテラル**のときだけで、`+` で連結した実行時の String では
        //   記号がそのまま描かれる（実測: 画面に `**System キーチェーン**` と出た）。
        Text(CredentialSetupInstructions.explanation(for: strategy))
            .font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 82)
    }

    /// keychainReference lane: この画面でパスワードを保存・更新・削除する。
    ///
    /// ★ V3 WP-D 決定 1: **保存トグルを置かない**。この lane は
    ///   「ユーザーID とパスワードを暗号化して保存する」ことが前提で、
    ///   保存しない選択には置き場所が無い（保存しなければ接続もできない）。
    ///   トグルを残すと「off で保存」という、キーチェーンの実体と設定が
    ///   食い違う状態を作れてしまう。消す手段は下の削除ボタン 1 つに寄せる。
    @ViewBuilder
    private func keychainReferenceFields(_ profile: ConnectionProfile?) -> some View {
        // ★ WP19: 文言・記号・削除ボタン・ヒントの判断は `KeychainFieldPresentation`
        //   （真理値表は `PresentationKeychainFieldTests`）。ここは 1 対 1 で描くだけ。
        let field = KeychainFieldPresentation(availability: editor.availability, profile: profile)
        VStack(alignment: .leading, spacing: 10) {
            // ユーザーの入力欄はすぐ上にある（同じ値を読み取り専用で重ねて出さない）。
            labelled("パスワード") {
                SecureField(field.placeholder, text: $password)
                    .focused($passwordFocused)
            }

            // ★ 削除ボタンの呼び出しを 2 腕に分けて残す（確認不能／保存済み）。
            //   確認不能を専用の腕で描くことと、失敗ロック（`.disabled`）が両方の
            //   削除ボタンに付いていることを `CredentialLaneUIPinTests` が固定している。
            if storedPasswordUnverified {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    statusLabel(field.status)
                    Spacer(minLength: 8)
                    if field.showsDelete {
                        Button("保存したパスワードを削除") { deleteStoredPassword(profile) }
                            .disabled(profile == nil || editor.mustReopen)
                    }
                }
                .padding(.leading, 82)
            } else if hasStoredPassword {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    statusLabel(field.status)
                    Spacer(minLength: 8)
                    if field.showsDelete {
                        Button("保存したパスワードを削除") { deleteStoredPassword(profile) }
                            .disabled(profile == nil || editor.mustReopen)
                    }
                }
                .padding(.leading, 82)
            }
            if let hint = field.hint {
                Text(hint)
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 82)
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    /// 保存状態の 1 行（`KeychainFieldPresentation.status`）。未保存なら何も描かない。
    @ViewBuilder
    private func statusLabel(_ status: KeychainFieldPresentation.Status?) -> some View {
        if let status {
            Label(status.text, systemImage: status.systemImage)
                .font(.footnote).foregroundStyle(status.tint.style)
        }
    }

    /// rootFile lane（および無効な legacy lane）: 現行の sudo コマンド案内をそのまま。
    @ViewBuilder
    private func terminalInstructions(username: String) -> some View {
        // ★ WP18: 表示とコピーは同じ文字列（組み立ては 1 回）。ユーザー名は入力中の値
        //   （同じ画面で直せるので、検査に通る前から案内を追従させる）。
        let command = CredentialSetupInstructions.command(
            for: editor.strategy, username: username,
            toolPath: CredentialToolLocation.displayPath)
        VStack(alignment: .leading, spacing: 8) {
            Text("パスワードはこの画面では入力しません。ターミナルで次を実行してください。パスワードは対話で聞かれるので、"
                 + "コマンド履歴にもプロセス一覧にも残りません。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 8) {
                Text(command)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(Color.primary.opacity(0.06)))
                Button(copied ? "コピーしました" : "コピー") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                }
                .disabled(username.isEmpty)
            }
            // コピーの後にユーザー名を直したら「コピーしました」を取り消す（クリップボードは古い）。
            .onChange(of: command) { _, _ in copied = false }

            if !CredentialToolLocation.isBesideTheApp {
                // ★ 嘘をつかない: このパスは**この App の隣には無い**。
                //   `sstpcred` は製品バンドルに入れない方針なので、リポジトリから使う。
                Text("sstpcred は製品バンドルに含めていません（root で動く管理ツールなので"
                     + "配布物に混ぜない方針）。上のコマンドはリポジトリのルートで実行してください。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 保存・削除（キーチェーンに触る 2 箇所）

    /// 保存ボタンの本体。lane ごとに**やることが全く違う**ので、ここで分ける。
    ///
    /// ★ V3 WP-D 決定 2: rootFile lane（と無効な legacy lane）はキーチェーンに
    ///   一切触れない。この lane の資格情報の唯一の入口は root 専用ファイルで、
    ///   この画面には秘密を受け取る欄が無い（`terminalInstructions`）。だから
    ///   「検査 → プロファイル保存 → 閉じる」だけにする。
    ///
    ///   旧実装はここで `ProfileCommitDecision.preflight` →
    ///   `ProfileCommitTransaction.run` を通していたが、`preflight` は
    ///   keychainReference 以外では常に `.proceed(credentialAction: .none)` を
    ///   返すので、`.store` / `.deleteStored` の巻き戻し機構には**到達しなかった**
    ///   （keychainReference は上の分岐で `commitSecureProfile` へ抜ける）。
    ///   到達不能なコードに付いていたテストは、利用者が押す保存を 1 行も試して
    ///   いなかったので、機構ごと削除して現行経路の実配線テストへ置き換えた
    ///   （`SecureProfileCommitTests`）。
    private func commit(_ profile: ConnectionProfile?, strategy: CredentialStrategy) {
        guard let profile else { return }
        if strategy == .keychainReference {
            commitSecureProfile(profile)
            return
        }
        do {
            try onCommit(profile)
        } catch {
            // 失敗を黙って閉じない（閉じると「保存したつもり」になる）。
            credentialError = "接続先を保存できませんでした（\(error)）。"
            return
        }
        credentialError = nil
        draft = nil
    }

    private func deleteStoredPassword(_ profile: ConnectionProfile?) {
        password = ""
        credentialError = nil
        editor.delete(profile)
    }

    /// 表示にも保存判定にも使う。確認不能を「項目なし」と扱わない。
    private func refreshStoredPasswordFlag(_ profile: ConnectionProfile?,
                                           strategy: CredentialStrategy) {
        guard strategy == .keychainReference else { return }
        editor.refresh(profile)
    }

    /// 入力・状態管理・Keychain配線は実行テストと共通のセッションへ委譲する。
    private func commitSecureProfile(_ profile: ConnectionProfile) {
        if editor.commit(profile: profile, isNew: draft?.isNew ?? false,
                         password: &password, journal: journal, publish: onCommit) {
            draft = nil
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

/// 資格情報の登録案内を、編集画面と接続ログで同じ選択から組み立てる。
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
        case .keychainReference:
            // ★ V3 WP-D 決定 1・6: 保存トグルを廃止したので「保存されます」を
            //   前提として書く。断定するのは保存の事実（暗号化保存する・
            //   ユーザーID も一緒に入る）だけで、「別 OS ユーザー・他アプリから
            //   読めない」（U2）は**まだ実機で測っていない**ので、同じ文の中で
            //   測定中であることを明示する。断定はしない。
            //   self-audit 指摘: 「だけが読めます」と現在形で断定すると、その同じ性質を
            //   括弧内で「測定中」と言うことになり自己矛盾する。主張は「設計上」で限定する。
            return "パスワードはユーザーIDと一緒に OS のキーチェーンへ暗号化保存されます。"
                + "設計上、このアプリと VPN 拡張だけが読める領域です"
                + "（別 OS ユーザー・他アプリからの読み取り不可は実機で測定中）。"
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
        case .keychainReference:
            // ★ 「ログインキーチェーン」とは書かない: 現行方式は Data Protection
            //   キーチェーンで、login キーチェーンではない（docs/appstore-credential-
            //   implementation.md）。散文が実装の逆方向へ腐るのを塞ぐ。
            return "資格情報は OS のキーチェーンに暗号化保存した項目から拡張が読みます。"
        }
    }

    static func command(for strategy: CredentialStrategy,
                        profile: ConnectionProfile?,
                        toolPath: String) -> String {
        command(for: strategy, username: profile?.username ?? "", toolPath: toolPath)
    }

    static func command(for strategy: CredentialStrategy,
                        username rawUsername: String,
                        toolPath: String) -> String {
        let username = shellQuote(rawUsername)
        switch strategy {
        case .systemKeychain:
            return "（無効な資格情報経路）"
        case .rootFile:
            return "sudo \(safeExecutable(toolPath)) --install-file --user \(username)"
        case .appSupplied:
            return "（v22では無効な資格情報経路）"
        case .keychainReference:
            // ★ この lane には「ターミナルで実行するコマンド」が無い。
            //   もっともらしいコマンドを出してはならない（打っても何も起きない）。
            return "（この画面で保存します。ターミナル操作は不要です）"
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
    /// 起動中に変わらないので 1 回だけ調べる（画面の評価のたびにファイルを見ない）。
    static let besideTheApp: URL? = {
        let sibling = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent(toolName)
        return FileManager.default.isExecutableFile(atPath: sibling.path) ? sibling : nil
    }()

    static var isBesideTheApp: Bool { besideTheApp != nil }

    /// 画面に出す形。実物が見つかればその絶対パス、見つからなければリポジトリ相対。
    static var displayPath: String {
        besideTheApp?.path ?? "./build/\(toolName)"
    }
}
