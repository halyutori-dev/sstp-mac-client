// sstpcred — System キーチェーンに拡張用の資格情報を置く**管理ツール**。
// root で実行する（`sudo`）。製品バンドルには入れない。
//
// ★ なぜ専用ツールが必要か（実測で確定）:
//   `security add-generic-password` の `-w` は **必ず次のトークンを値として食う**
//   （`-w -U` と書くと "-U" が保存された。実測 2 バイト）。対話プロンプトにするには
//   `-w` を最後に置く必要があるが、System キーチェーンの指定は位置引数で最後なので
//   両立しない（後ろに置くと Usage エラー）。
//   ⇒ パスワードを argv に出さずに System キーチェーンへ入れる手段が無い。
//
// ★ 拡張はサンドボックス下の root で動く。アプリはサンドボックス下の非 root なので
//   System キーチェーンに書けない。このツールは**サンドボックス無し・root**で走る。
//
// ★ パスワードは端末から**エコーなし**で読む。argv にもファイルにも履歴にも出さない。
//   パイプで渡すこともできる（`... | sudo sstpcred --install --user test`）。

import Foundation
import Security
import SSTPCore
import SSTPKeychain
import SSTPMacIdentity
import Darwin

let service = KeychainCredentialStore.service   // SSTPMacIdentity（golden は MacIdentityPinTests）
let systemKeychainPath = "/Library/Keychains/System.keychain"

/* RootCredentialFileStore owns the file publish/read/remove implementation. */
func installCredentialFile(path: String, username: String, secret: [UInt8]) throws {
    try RootCredentialFileStore().install(path: path, username: username, secret: secret)
}


func die(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("ERROR " + message + "\n").utf8))
    exit(code)
}

func say(_ s: String) { print(s); fflush(stdout) }

func arg(_ flag: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
    return a[i + 1]
}

func openSystemKeychain() -> SecKeychain {
    var kc: SecKeychain?
    let status = SecKeychainOpen(systemKeychainPath, &kc)
    guard status == errSecSuccess, let kc else {
        die("System キーチェーンを開けない (OSStatus \(status))")
    }
    return kc
}

/// 端末からエコーなしで読む。端末でなければ stdin の 1 行を読む。
func readSecret(prompt: String) -> [UInt8] {
    if isatty(STDIN_FILENO) == 1 {
        guard let raw = getpass(prompt) else { die("パスワードを読めなかった") }
        let bytes = Array(String(cString: raw).utf8)
        // getpass の内部バッファを潰す。
        var p = raw
        while p.pointee != 0 { p.pointee = 0; p += 1 }
        return bytes
    }
    guard let line = readLine(strippingNewline: true) else {
        die("stdin からパスワードを読めなかった")
    }
    return Array(line.utf8)
}

// FourCharCode の属性タグ。Swift の SecItemAttr 列挙は環境差があるので、
// 文字から組み立てて意図が読める形にする。
func fourCharCode(_ s: String) -> FourCharCode {
    precondition(s.utf8.count == 4)
    var v: FourCharCode = 0
    for b in s.utf8 { v = (v << 8) | FourCharCode(b) }
    return v
}
let serviceAttrTag = fourCharCode("svce")
let accountAttrTag = fourCharCode("acct")

/// 「どのアプリからでも読める」ACL を作る。`security -A` と同等。
///
/// ★ なぜ必要か（実測）: `SecKeychainAddGenericPassword` が作る項目は
///   **作成元アプリだけを信頼する ACL** を持つ。拡張は別バイナリなので読めず、
///   キーチェーンは利用者に許可を求めようとするが拡張には UI が無いため
///   `errSecInteractionNotAllowed (-25308)` になる。
///
/// ★ トレードオフ: 本来は拡張の実行ファイルだけを信頼したい。しかし拡張の実体パスは
///   `/Library/SystemExtensions/<UUID>/…` で**バージョン更新ごとに変わる**ので、
///   特定パスを信頼する ACL は更新のたびに壊れる。
///
/// ★ ここには「項目は root 専用の System キーチェーンにあるので、実質的な露出は
///   root に限られる」と書いてあった。**2026-08-30 の実測でこれは偽と判明した** —
///   非 root プロセスがこの形の項目を読めた（docs/security-measurements.md の
///   VERDICT を参照）。つまりこの ACL を選んだ根拠は成立していない。
///   キーは (固定 service, username) で uid を含まないので、この Mac の
///   どの OS ユーザーからでも同じ 1 件に到達できる。
///   ⇒ 出荷ゲートは notarize 可能な成果物の生成を止めている。
///     対処（ACL 再設計）が済むまで、この露出は「既知で未解決」である。
func makeAnyApplicationAccess(label: String) -> SecAccess? {
    var access: SecAccess?
    guard SecAccessCreate(label as CFString, nil, &access) == errSecSuccess,
          let access else { return nil }
    var aclList: CFArray?
    guard SecAccessCopyACLList(access, &aclList) == errSecSuccess,
          let acls = aclList as? [SecACL] else { return access }
    for acl in acls {
        var apps: CFArray?
        var desc: CFString?
        var prompt = SecKeychainPromptSelector()
        guard SecACLCopyContents(acl, &apps, &desc, &prompt) == errSecSuccess else { continue }
        // 信頼アプリを nil にすると「どのアプリでも可」になる。
        // プロンプトも外す（拡張には UI が無く、出せないと -25308 になる）。
        _ = SecACLSetContents(acl, nil, desc ?? (label as CFString), SecKeychainPromptSelector())
    }
    return access
}

/// ACL が実際に「アプリ制限なし」になっているかを構造的に確認する。
/// 「作れた」を「読める」と読まないための検査。
func aclIsUnrestricted(_ access: SecAccess) -> Bool {
    var aclList: CFArray?
    guard SecAccessCopyACLList(access, &aclList) == errSecSuccess,
          let acls = aclList as? [SecACL], !acls.isEmpty else { return false }
    for acl in acls {
        var apps: CFArray?
        var desc: CFString?
        var prompt = SecKeychainPromptSelector()
        guard SecACLCopyContents(acl, &apps, &desc, &prompt) == errSecSuccess else { return false }
        if let apps, CFArrayGetCount(apps) > 0 { return false }
    }
    return true
}

/// 項目を作る。`SecKeychainAddGenericPassword` は SecAccess を受け取れないので
/// `SecKeychainItemCreateFromContent` を使う。
func addGenericPassword(keychain: SecKeychain, service: String, account: String,
                        secret: [UInt8], access: SecAccess?) -> OSStatus {
    guard let svcC = strdup(service), let acctC = strdup(account) else { return errSecAllocate }
    defer { free(svcC); free(acctC) }
    var attrs = [
        SecKeychainAttribute(tag: serviceAttrTag, length: UInt32(strlen(svcC)),
                             data: UnsafeMutableRawPointer(svcC)),
        SecKeychainAttribute(tag: accountAttrTag, length: UInt32(strlen(acctC)),
                             data: UnsafeMutableRawPointer(acctC)),
    ]
    return attrs.withUnsafeMutableBufferPointer { buf -> OSStatus in
        var list = SecKeychainAttributeList(count: UInt32(buf.count), attr: buf.baseAddress)
        var item: SecKeychainItem?
        return secret.withUnsafeBufferPointer { sec -> OSStatus in
            // Swift では SecItemClass の名前付きメンバが公開されていないので
            // FourCharCode 'genp'（generic password）から作る。実測で確認済み。
            SecKeychainItemCreateFromContent(
                SecItemClass(rawValue: fourCharCode("genp"))!, &list,
                UInt32(sec.count), sec.baseAddress,
                keychain, access, &item)
        }
    }
}

let mode = CommandLine.arguments.dropFirst().first ?? ""

switch mode {
#if SSTP_PROBES
case "--probe-credential-paths":
    // 案 A（root 専用ファイル）の可否を測るための書き手。
    //
    // ★ 何を測るのか: 「root なら任意のパスへ書ける」は真だが、
    //   **拡張がそれを読めるか**は別問題である。システム拡張は root でも sandbox の
    //   中に居り、実測で「root が利用者の group container へ書くと EPERM」
    //   （docs/gui.md 潰れた経路 4）が確定している。読み手側の可否は
    //   拡張の probe（PacketTunnelProvider.probeCredentialFilePaths）が記録する。
    //
    // ★ 中身は秘密ではない固定バイト 1 個。**本番の資格情報は書かない**し、
    //   ファイル名も本番とは別（credential-path-probe.bin）。
    guard geteuid() == 0 else {
        die("root で実行してください: sudo \(CommandLine.arguments[0]) --probe-credential-paths", 77)
    }
    say("候補パスへ 0600 root:wheel のマーカーを置く（中身は 1 バイトの固定値）")
    var wrote = 0
    for path in CredentialFilePaths.probePaths {
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700,
                                                                 .ownerAccountID: 0,
                                                                 .groupOwnerAccountID: ExtendedACL.wheelGID() ?? 0])
            let attrs = try FileManager.default.attributesOfItem(atPath: dir)
            let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
            let owner = (attrs[.ownerAccountID] as? NSNumber)?.intValue ?? -1
            let group = (attrs[.groupOwnerAccountID] as? NSNumber)?.intValue ?? -1
            guard mode == 0o700, owner == 0, group == Int(ExtendedACL.wheelGID() ?? gid_t.max) else {
                say("  SKIP \(dir): 親ディレクトリの mode/uid/gid が想定外")
                continue
            }
        } catch {
            say("  SKIP dir=\(dir) を作れない: \(error.localizedDescription)")
            continue
        }
        // ★ 0600 で**作った時点から**閉じる（あとで chmod する形にすると、
        //   その隙に読まれうる）。temp + atomic rename も同じ理由で使う。
        let tmp = path + ".tmp"
        FileManager.default.createFile(atPath: tmp, contents: Data([0x41]),
                                       attributes: [.posixPermissions: 0o600,
                                                    .ownerAccountID: 0,
                                                    .groupOwnerAccountID: 0])
        do {
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: path),
                                                      withItemAt: URL(fileURLWithPath: tmp))
        } catch {
            // replaceItemAt は宛先が無いと失敗することがあるので move で代替する。
            try? FileManager.default.removeItem(atPath: path)
            do { try FileManager.default.moveItem(atPath: tmp, toPath: path) }
            catch {
                say("  FAIL path=\(path): \(error.localizedDescription)")
                try? FileManager.default.removeItem(atPath: tmp)
                continue
            }
        }
        // 実際の権限を読み戻して確かめる（「書けた」と「0600 になった」は別）。
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let perm = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? -1
        let owner = (attrs?[.ownerAccountID] as? NSNumber)?.intValue ?? -1
        say("  OK   path=\(path) mode=\(String(perm, radix: 8)) uid=\(owner)")
        if perm != 0o600 || owner != 0 {
            say("       ⚠️  期待は mode=600 uid=0。ここが違うと測定の意味が変わる")
        }
        wrote += 1
    }
    guard wrote > 0 else {
        die("どの候補にも置けなかった。測定不能", 1)
    }
    say("")
    say("置けた候補: \(wrote) / \(CredentialFilePaths.probePaths.count)")
    say("次: SSTP_PROBES=1 で作った版で接続を 1 回試し、拡張のログを読む")
    say("  log show --last 5m --predicate 'subsystem == \"com.ratrun.sstpclient.tunnel\"' \\")
    say("    | grep -E 'credential-path probe|startTunnel options'")
    say("後片付け: sudo \(CommandLine.arguments[0]) --probe-credential-paths-clean")
    exit(0)

case "--probe-credential-paths-clean":
    guard geteuid() == 0 else {
        die("root で実行してください: sudo \(CommandLine.arguments[0]) --probe-credential-paths-clean", 77)
    }
    for path in CredentialFilePaths.probePaths {
        if FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.removeItem(atPath: path)
            say("  removed \(path)")
        }
    }
    say("マーカーを片付けた")
    exit(0)
#endif

case "--install-file":
    // 案 A の書き手。**System キーチェーンではなく root 専用 0600 ファイル**へ置く。
    //
    // ★ なぜ別サブコマンドにするか: `--install` は System キーチェーンへ書く既存経路で、
    //   M1 の実測でそこは**全 OS ユーザーから読める**と分かっている。両方を同じ
    //   コマンドにすると「どちらに置いたか」が曖昧になる。置き場所は明示させる。
    //
    // ★ 規律: 0600 で**作った時点から**閉じる（後で chmod すると隙ができる）。
    //   temp + atomic rename。書いたら**読み戻して**同じ資格情報が取れることを確かめる
    //   （「書けた」と「読める」は別。このリポジトリで何度も踏んだ形）。
    guard geteuid() == 0 else {
        die("root で実行してください: sudo \(CommandLine.arguments[0]) --install-file --user <name>", 77)
    }
    guard let account = arg("--user"), !account.isEmpty else {
        die("--user <name> が必要", 64)
    }
    say("""
        ⚠️  この資格情報は **root 専用ファイル**に置きます。
            置き場所の候補（拡張が読めた最初のものが使われます）:
        \(CredentialFilePaths.candidateDirectories.map { "              \($0)" }.joined(separator: "\n"))
            ファイル名: \(CredentialFilePaths.credentialFileName)  mode 0600 uid 0 gid wheel extended ACLなし

            root:wheel・0600・親ディレクトリ検査・extended ACL なしを満たす場合だけ、root の読み手が採用します。
            ただし**保存時の暗号化はありません**（平文。FileVault が全体を守りますが、
            バックアップは露出面になります）。docs/limitations.md を参照。

            System キーチェーン（--install）は、この Mac の全 OS ユーザーから
            読めることが実測で確定しています（docs/security-measurements.md）。
        """)

    var fileSecret = readSecret(prompt: "SSTP パスワード（表示されません）: ")
    defer { for i in fileSecret.indices { fileSecret[i] = 0 } }
    guard !fileSecret.isEmpty else { die("空のパスワードは受け付けない", 65) }
    if fileSecret.count < 4 {
        die("パスワードが \(fileSecret.count) バイトしかない。取り違えの可能性が高いので保存しない。", 65)
    }

    var written: [String] = []
    guard let wheel = ExtendedACL.wheelGID() else {
        die("wheel グループを取得できないため保存しない", 1)
    }
    for dir in CredentialFilePaths.candidateDirectories {
        let path = "\(dir)/\(CredentialFilePaths.credentialFileName)"
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700,
                                                                 .ownerAccountID: 0,
                                                                 .groupOwnerAccountID: wheel])
            let attrs = try FileManager.default.attributesOfItem(atPath: dir)
            let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
            let owner = (attrs[.ownerAccountID] as? NSNumber)?.intValue ?? -1
            let group = (attrs[.groupOwnerAccountID] as? NSNumber)?.intValue ?? -1
            guard mode == 0o700, owner == 0, group == Int(wheel) else {
                say("  SKIP \(dir): 親ディレクトリの mode/uid/gid が想定外")
                continue
            }
        } catch {
            say("  SKIP \(dir): ディレクトリを作れない（\(error.localizedDescription)）")
            continue
        }
        do {
            try installCredentialFile(path: path, username: account, secret: fileSecret)
            say("  OK   \(path) mode=600 uid=0 gid=wheel extended-acl=none secret.len=\(fileSecret.count)")
            written.append(path)
        } catch {
            // Error descriptions are case names only; never print credential bytes.
            say("  SKIP \(path): \(error)")
        }
    }

    guard !written.isEmpty else {
        die("どの候補にも置けなかった。資格情報は保存されていない", 1)
    }
    say("")
    say("置けた候補: \(written.count) / \(CredentialFilePaths.candidateDirectories.count)")
    say("次: アプリの設定で資格情報の経路を「root 専用ファイル」にして接続する。")
    say("    拡張は候補を順に試し、どのパスで読めたかをログに残す:")
    say("      log show --last 5m --predicate 'subsystem == \"com.ratrun.sstpclient.tunnel\"' \\")
    say("        | grep -E '資格情報'")
    exit(0)

case "--remove-file":
    guard geteuid() == 0 else {
        die("root で実行してください: sudo \(CommandLine.arguments[0]) --remove-file", 77)
    }
    var removed = 0
    var failures = 0
    let store = RootCredentialFileStore()
    for dir in CredentialFilePaths.candidateDirectories {
        let path = "\(dir)/\(CredentialFilePaths.credentialFileName)"
        let result = store.removeArtifacts(at: path)
        for target in result.removed {
            say("  removed \(target)")
            removed += 1
        }
        for target in result.failures {
            say("  FAIL \(target): 削除または存在確認に失敗")
            failures += 1
        }
    }
    if failures > 0 {
        die("資格情報ファイルの削除に失敗した（\(failures) 件）", 1)
    }
    say(removed > 0 ? "資格情報ファイルを削除した（\(removed) 件）" : "資格情報ファイルは無かった")
    exit(0)

case "--install":
    // ★ 保存の前に、この保存先が**何を守れないか**を必ず言う。
    //
    //   ここで述べるのは M1 の測定結果ではなく、**設計上つねに真な事実**である:
    //   項目のキーは (service, account) = (固定の service 文字列, --user の値) で、
    //   **OS ユーザーの uid も所有者も、接続先ホストも含まない**。
    //   保存先も System キーチェーンなので、1 台の Mac の複数 OS ユーザーは
    //   同じ資格情報を共有する。さらに service が固定なので、**同じ username を使う
    //   別の接続先も同じ 1 件を共有する**。
    //   単一ユーザー・単一接続先の環境では運用上の制限にならないが、
    //   配布物の cross-user 境界としては扱えない。
    //
    //   ★ ここは一度間違えた: 計画と doc が「account は (host, username) から作られる」
    //     と書いていたのをそのまま警告文へ写したが、実装に host は入っていない
    //     （このツールに --host は無く、service は上の定数）。分離を過大に見せる
    //     誤りだったので、実装を読み直して直した。
    //     test-sstpcred-warning.sh が host を主張し直さないことを固定する。
    //
    //   ★ このツールは測定を行わない。だから「非 root から読めた／読めなかった」を
    //     ここで主張してはならない（実測していないことを実測したように書かない）。
    //     判定は docs/security-measurements.md の記録が持ち、未解決の間は
    //     build-app.sh が notarize 可能な成果物の生成を止める。
    //     測定に基づく分岐（判定不能なら die、`--allow-unverified-acl`）は WP12 の
    //     仕事で、M1 が未実測の間は着手できないため未実装。
    //
    //   root 権限の確認より**前**に出す。権限不足で失敗する試行でも、
    //   利用者はこの性質を知っておくべきだから（副作用は無い）。
    say("""
        ⚠️  この資格情報は、この Mac の**全 OS ユーザーで共有される**。
            保存先: \(systemKeychainPath)
            項目のキーは (service, account) = ("\(service)", --user の値) で、
            OS ユーザーの uid も所有者も、接続先ホストも含まない。
            ⇒ 複数ユーザーの Mac では cross-user の境界として扱えない。
            ⇒ 同じ --user を使う別の接続先も、この 1 件を共有する。

            非 root プロセスがこの秘密を読めるかどうかは、このツールでは
            確認していない（測定は行わない）。判定と根拠は
            docs/security-measurements.md を見ること。判定が未解決の間、
            build-app.sh は notarize 可能な成果物を作らせない。

            保存は続行する（これが唯一の復旧経路なので塞がない）。
            中止するなら Ctrl-C。
        """)
    guard geteuid() == 0 else {
        die("root で実行してください: sudo \(CommandLine.arguments[0]) --install --user <name>", 77)
    }
    guard let account = arg("--user"), !account.isEmpty else {
        die("--user <name> が必要", 64)
    }
    let kc = openSystemKeychain()

    var secret = readSecret(prompt: "SSTP パスワード（表示されません）: ")
    defer { for i in secret.indices { secret[i] = 0 } }
    guard !secret.isEmpty else { die("空のパスワードは受け付けない", 65) }
    // 明らかに短い値は取り違えの可能性が高い。**黙って保存しない。**
    // 実際に "-U"（2 バイト）が保存されて認証が失敗した経緯がある。
    if secret.count < 4 {
        die("パスワードが \(secret.count) バイトしかない。取り違えの可能性が高いので保存しない。", 65)
    }

    // 既存があれば消してから入れる（更新経路と追加経路を分けると古い値が残りうる）。
    var existing: SecKeychainItem?
    let found = SecKeychainFindGenericPassword(
        kc, UInt32(service.utf8.count), service, UInt32(account.utf8.count), account,
        nil, nil, &existing)
    if found == errSecSuccess, let item = existing {
        let del = SecKeychainItemDelete(item)
        if del == errSecSuccess {
            say("既存項目を削除")
        } else {
            // ★ 既存項目の ACL がこのバイナリを信頼していないと削除できない
            //   （-25308 = errSecInteractionNotAllowed）。黙って上書きせず、
            //   手当ての手順を名指しで出す。
            say("既存項目を削除できなかった (OSStatus \(del))")
            die("""
                先に既存項目を消してから再実行してください:
                  sudo security delete-generic-password -s \(service) \(systemKeychainPath)
                （古い項目の ACL がこのツールを信頼していないため削除できません）
                """)
        }
    }

    // ★ ACL を「どのアプリでも可」にする。既定の ACL は作成元だけを信頼するので、
    //   別バイナリである拡張から読むと errSecInteractionNotAllowed (-25308) になる（実測）。
    guard let access = makeAnyApplicationAccess(label: "SSTP Client") else {
        die("ACL を作れなかった")
    }
    guard aclIsUnrestricted(access) else {
        die("ACL がアプリ制限付きのまま。拡張から読めないので保存しない。")
    }
    say("ACL: アプリ制限なし（拡張から読めるようにするため）")

    let status = addGenericPassword(keychain: kc, service: service, account: account,
                                    secret: secret, access: access)
    guard status == errSecSuccess else {
        die("保存に失敗 (OSStatus \(status))")
    }
    // 「保存できた」と「読み戻せる」は別。長さだけ出す（値は出さない）。
    var outLen: UInt32 = 0
    var outData: UnsafeMutableRawPointer?
    let re = SecKeychainFindGenericPassword(
        kc, UInt32(service.utf8.count), service, UInt32(account.utf8.count), account,
        &outLen, &outData, nil)
    guard re == errSecSuccess, let outData else {
        die("保存はできたが読み戻せない (OSStatus \(re))")
    }
    let readBack = Int(outLen)
    SecKeychainItemFreeContent(nil, outData)
    guard readBack == secret.count else {
        die("読み戻した長さが一致しない (\(readBack) != \(secret.count))")
    }
    say("OK service=\(service) account=\(account) secret.len=\(secret.count) readback.len=\(readBack)")
    say("keychain=\(systemKeychainPath)")
    exit(0)

case "--verify":
    // root でなくても項目の**存在**は確認できないので root を要求する。
    guard geteuid() == 0 else {
        die("root で実行してください: sudo \(CommandLine.arguments[0]) --verify --user <name>", 77)
    }
    guard let account = arg("--user"), !account.isEmpty else { die("--user が必要", 64) }
    let kc = openSystemKeychain()
    var outLen: UInt32 = 0
    var outData: UnsafeMutableRawPointer?
    let status = SecKeychainFindGenericPassword(
        kc, UInt32(service.utf8.count), service, UInt32(account.utf8.count), account,
        &outLen, &outData, nil)
    guard status == errSecSuccess, let outData else {
        die("見つからない (OSStatus \(status))", 1)
    }
    let len = Int(outLen)
    SecKeychainItemFreeContent(nil, outData)
    say("FOUND service=\(service) account=\(account) secret.len=\(len)")
    exit(0)

case "--remove":
    guard geteuid() == 0 else { die("root で実行してください", 77) }
    guard let account = arg("--user"), !account.isEmpty else { die("--user が必要", 64) }
    let kc = openSystemKeychain()
    var item: SecKeychainItem?
    let found = SecKeychainFindGenericPassword(
        kc, UInt32(service.utf8.count), service, UInt32(account.utf8.count), account,
        nil, nil, &item)
    guard found == errSecSuccess, let item else { die("見つからない (OSStatus \(found))", 1) }
    let status = SecKeychainItemDelete(item)
    guard status == errSecSuccess else { die("削除に失敗 (OSStatus \(status))") }
    say("REMOVED service=\(service) account=\(account)")
    exit(0)

case "--selftest":
    // ★ root も System キーチェーンも触らずに、add → 読み戻し → 長さ検査 → 削除の
    //   API 経路そのものを実測する。使い捨てキーチェーンを作って消すだけ。
    //   「ビルドが通った」を「保存できる」と読まないための検査。
    let tmp = "/tmp/sstpcred-selftest-\(getpid()).keychain"
    unlink(tmp)
    var kc: SecKeychain?
    let pw = Array("selftest-passphrase".utf8)
    let created = pw.withUnsafeBufferPointer { buf in
        SecKeychainCreate(tmp, UInt32(buf.count), buf.baseAddress!, false, nil, &kc)
    }
    guard created == errSecSuccess, let kc else {
        die("使い捨てキーチェーンを作れない (OSStatus \(created))")
    }
    defer { SecKeychainDelete(kc); unlink(tmp) }

    var failures = 0
    func check(_ ok: Bool, _ label: String) {
        say((ok ? "  PASS " : "  FAIL ") + label)
        if !ok { failures += 1 }
    }

    let acct = "selftest-account"
    for length in [4, 5, 37, 128] {
        let secret = [UInt8](repeating: 0x41, count: length)
        // 追加
        // 本番と同じ ACL 経路を通す（本番だけ別経路にすると検査が意味を失う）。
        let access = makeAnyApplicationAccess(label: "selftest")
        check(access != nil, "len=\(length) ACL 生成")
        if let access { check(aclIsUnrestricted(access), "len=\(length) ACL がアプリ制限なし") }
        let add = addGenericPassword(keychain: kc, service: service, account: acct,
                                     secret: secret, access: access)
        check(add == errSecSuccess, "len=\(length) 追加 (OSStatus \(add))")
        // 読み戻し
        var outLen: UInt32 = 0
        var outData: UnsafeMutableRawPointer?
        let find = SecKeychainFindGenericPassword(kc,
            UInt32(service.utf8.count), service,
            UInt32(acct.utf8.count), acct, &outLen, &outData, nil)
        check(find == errSecSuccess, "len=\(length) 読み戻し (OSStatus \(find))")
        check(Int(outLen) == length, "len=\(length) 長さ一致 (読み戻し \(outLen))")
        if let outData {
            let got = [UInt8](UnsafeRawBufferPointer(start: outData, count: Int(outLen)))
            check(got == secret, "len=\(length) 内容がバイト単位で一致")
            SecKeychainItemFreeContent(nil, outData)
        }
        // 削除（次の長さで「既存を消してから入れる」経路も踏む）
        var item: SecKeychainItem?
        _ = SecKeychainFindGenericPassword(kc,
            UInt32(service.utf8.count), service,
            UInt32(acct.utf8.count), acct, nil, nil, &item)
        if let item { check(SecKeychainItemDelete(item) == errSecSuccess, "len=\(length) 削除") }
    }

    // ★ decoy: 存在しない account を引いて**見つからない**ことを確認する。
    //   「常に成功する検索」で全緑になるのを防ぐ。
    var dLen: UInt32 = 0
    var dData: UnsafeMutableRawPointer?
    let absent = "no-such-account"
    let miss = SecKeychainFindGenericPassword(kc,
        UInt32(service.utf8.count), service,
        UInt32(absent.utf8.count), absent, &dLen, &dData, nil)
    if let dData { SecKeychainItemFreeContent(nil, dData) }
    check(miss != errSecSuccess, "存在しない account は見つからない (OSStatus \(miss)) — 検索に検出力がある")

    say(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
    exit(failures == 0 ? 0 : 1)

default:
    say("""
    sstpcred — System キーチェーンに拡張用の資格情報を置く管理ツール（root で実行）

      sudo sstpcred --install --user <name>    パスワードを端末から読んで保存
      sudo sstpcred --verify  --user <name>    存在と長さだけ表示（値は出さない）
      sudo sstpcred --remove  --user <name>    削除
      sstpcred --selftest                     API 経路の自己検査（root 不要）

    パスワードは端末からエコーなしで読む。argv にもファイルにも履歴にも出さない。
    パイプでも渡せる:  printf '%s\\n' "$PW" | sudo sstpcred --install --user test
    service = \(service)
    keychain = \(systemKeychainPath)
    """)
    exit(mode.isEmpty ? 64 : 0)
}
