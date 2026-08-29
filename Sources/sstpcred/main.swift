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

let service = "com.ratrun.sstpclient.vpn"
let systemKeychainPath = "/Library/Keychains/System.keychain"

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
///   特定パスを信頼する ACL は更新のたびに壊れる。項目は root 専用の System
///   キーチェーンにあるので、実質的な露出は root に限られる。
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
case "--install":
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
