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
        say("既存項目を削除 status=\(del)")
    }

    let status = secret.withUnsafeBufferPointer { buf -> OSStatus in
        SecKeychainAddGenericPassword(
            kc,
            UInt32(service.utf8.count), service,
            UInt32(account.utf8.count), account,
            UInt32(buf.count), buf.baseAddress!,
            nil)
    }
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
        let add = secret.withUnsafeBufferPointer { buf in
            SecKeychainAddGenericPassword(kc,
                UInt32(service.utf8.count), service,
                UInt32(acct.utf8.count), acct,
                UInt32(buf.count), buf.baseAddress!, nil)
        }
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
