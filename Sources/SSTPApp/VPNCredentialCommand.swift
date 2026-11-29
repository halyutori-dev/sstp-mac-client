#if SSTP_PROBES

// VPNCredentialCommand.swift — probe-only legacy `--set-credential` command.
// Production/runtime credential paths do not use this NetworkExtension reference;
// v22 production reads the root-only credential file.
//
// ★ パスワードは argv に出さない（`ps` と shell history と transcript に残る）。
//   ファイルにも書かない。stdin 一本。
//
// ★ PAP は平文なので、CLI 経路では **同意フレーズの完全一致**を要求する
//   （GUI 経路は「必ず off から始まるトグル + disabled なボタン」で置き換えている）。
//   既定で通らないことが重要で、経路ごとに手段が違うのは構わない。
//
// 使い方:
//   security find-generic-password -s sstp-live -w \
//     | "…/SSTPApp" --set-credential --user test --auth pap \
//         --pap-consent-phrase "send my password in cleartext to this server"

import Foundation
@preconcurrency import NetworkExtension
import SSTPCore

enum VPNCredentialCommand {

    private static func say(_ s: String) { print(s); fflush(stdout) }

    static func run(arguments: [String]) -> Never {
        setvbuf(stdout, nil, _IONBF, 0)

        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        guard let user = value("--user"), !user.isEmpty else {
            say("FAILED --user が必要"); exit(64)
        }
        // ★ 既定は MS-CHAPv2。PAP は明示的に選び、かつ同意フレーズを渡した場合だけ。
        let authRaw = value("--auth") ?? "mschapv2"
        // ★ MS-CHAPv2 のみ。PAP は型から消してあるので受け付けない。
        guard authRaw == "mschapv2" else {
            say("FAILED --auth は mschapv2 のみ（PAP は非対応。平文の経路は存在しません）")
            exit(64)
        }
        let host = value("--host") ?? "vpn624027891.vpnazure.net"
        let sni = value("--sni") ?? host
        let port = Int(value("--port") ?? "443") ?? 443


        // ★ stdin から読む。改行を落とす。空は拒否。
        guard let line = readLine(strippingNewline: true), !line.isEmpty else {
            say("FAILED パスワードが stdin から読めなかった（空）"); exit(66)
        }
        var bytes = Array(line.utf8)
        let length = bytes.count

        let reference: Data
        do {
            reference = try VPNCredentialStore.store(account: user, password: &bytes)
            let readBack = try VPNCredentialStore.verifyReadable(reference: reference)
            // 「保存できた」と「参照から読める」は別。長さだけ出す（値は出さない）。
            say("stored account=\(user) secret.len=\(length) readback.len=\(readBack)")
            guard readBack == length else {
                say("FAILED 読み戻した長さが一致しない（\(readBack) != \(length)）"); exit(1)
            }
        } catch {
            say("FAILED \(error)"); exit(1)
        }

        Task {
            do {
                let existing = try await NETunnelProviderManager.loadAllFromPreferences()
                let tunnelID = Bundle.main.object(forInfoDictionaryKey: "SSTPTunnelBundleIdentifier") as? String
                    ?? "com.ratrun.sstpclient.tunnel"
                let owned = existing.filter {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == tunnelID
                }
                guard ProviderManagerSelection.choose(
                    providerBundleIdentifiers: existing.map {
                        ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
                    }, expected: tunnelID) != .ambiguous else {
                    say("FAILED SSTPのVPN構成が複数あるため選択できない")
                    exit(1)
                }
                let manager = owned.first ?? NETunnelProviderManager()
                let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
                    ?? NETunnelProviderProtocol()
                proto.providerBundleIdentifier = tunnelID
                proto.serverAddress = host
                proto.username = user
                // ★ 平文ではなく**永続参照**を載せる。
                proto.passwordReference = reference
                proto.providerConfiguration = [
                    "host": host,
                    "port": NSNumber(value: port),
                    "sni": sni,
                    "auth": authRaw,
                    // Legacy probe-only keychain service; production provider does not read it.
                    "keychainService": VPNCredentialStore.service,
                    // 経路の広さ。既定は VPN 内部レンジだけ（"all" にすると全通信が
                    // トンネルへ吸われる。データプレーンを検証する前にやらない）。
                    "routes": value("--routes") ?? "vpn-subnet",
                ]
                manager.protocolConfiguration = proto
                manager.localizedDescription = "SSTP Client"
                manager.isEnabled = true
                manager.isOnDemandEnabled = false
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
                say("configuration updated host=\(host) user=\(user) auth=\(authRaw) "
                    + "passwordRef=present")
                say("DONE")
                exit(0)
            } catch {
                say("FAILED 構成の保存: \(error.localizedDescription)")
                exit(1)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            say("TIMEOUT 60 秒（承認ダイアログ待ちの可能性）"); exit(2)
        }
        dispatchMain()
    }
}

#endif
