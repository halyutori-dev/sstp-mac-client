#if SSTP_PROBES

// SystemExtensionActivationProbe.swift — GUI を立てずに有効化要求を 1 回出し、
// **どの段で止まったか**を印字して終わる診断。
//
// なぜ要るか: 「notarize が必須」という一次資料の記述は正しいが、それが**この構成で
// 実際に効くか**は測るまで分からない。人に notarize（Apple ID の app-specific password
// が必要）を頼む前に、entitlement と署名が OS に受理されるかだけを切り分ける。
//
// 到達点の読み方:
//   AWAITING_USER_APPROVAL … OS は要求を受理した。あとは人が System Settings で承認する
//   MISSING_ENTITLEMENT    … entitlement が profile に認可されていない
//   FORBIDDEN_BY_SYSTEM_POLICY … 署名は妥当だが方針で拒否（notarize 未了が典型）
//   LOCATION               … /Applications 配下ではない
//   EXTENSION_NOT_FOUND    … 実行ファイル名 ≠ bundle ID などバンドル構造の問題

import Foundation
import SystemExtensions
import os
import SSTPCore
import SSTPMacIdentity

enum SystemExtensionActivationProbe {

    private final class Delegate: NSObject, OSSystemExtensionRequestDelegate {
        func request(_ request: OSSystemExtensionRequest,
                     actionForReplacingExtension existing: OSSystemExtensionProperties,
                     withExtension ext: OSSystemExtensionProperties)
        -> OSSystemExtensionRequest.ReplacementAction {
            SystemExtensionActivationProbe.say("REPLACING \(existing.bundleShortVersion) -> \(ext.bundleShortVersion)")
            return .replace
        }

        func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
            SystemExtensionActivationProbe.say("REACHED AWAITING_USER_APPROVAL")
            SystemExtensionActivationProbe.say("  → OS は要求を受理した。entitlement と署名は通っている。")
            SystemExtensionActivationProbe.say("  → System Settings > 一般 > ログイン項目と機能拡張 で承認が必要。")
            exit(0)
        }

        func request(_ request: OSSystemExtensionRequest,
                     didFinishWithResult result: OSSystemExtensionRequest.Result) {
            SystemExtensionActivationProbe.say("FINISHED result=\(result.rawValue)"
                  + (result == .willCompleteAfterReboot ? " (要再起動。まだ動いていない)" : ""))
            exit(0)
        }

        func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
            let name: String
            if let e = error as? OSSystemExtensionError {
                switch e.code {
                case .unsupportedParentBundleLocation: name = "LOCATION"
                case .missingEntitlement:              name = "MISSING_ENTITLEMENT"
                case .validationFailed:                name = "VALIDATION_FAILED"
                case .authorizationRequired:           name = "AUTHORIZATION_REQUIRED"
                case .extensionNotFound:               name = "EXTENSION_NOT_FOUND"
                case .codeSignatureInvalid:            name = "CODE_SIGNATURE_INVALID"
                case .forbiddenBySystemPolicy:         name = "FORBIDDEN_BY_SYSTEM_POLICY"
                case .requestCanceled:                 name = "REQUEST_CANCELED"
                case .requestSuperseded:               name = "REQUEST_SUPERSEDED"
                case .duplicateExtensionIdentifer:     name = "DUPLICATE_IDENTIFIER"
                case .unknownExtensionCategory:        name = "UNKNOWN_CATEGORY"
                case .extensionMissingIdentifier:      name = "MISSING_IDENTIFIER"
                case .unknown:                         name = "UNKNOWN"
                @unknown default:                      name = "OTHER(\(e.code.rawValue))"
                }
            } else {
                name = "NON_SYSEX_ERROR"
            }
            SystemExtensionActivationProbe.say("FAILED \(name)")
            SystemExtensionActivationProbe.say("  detail: \(error.localizedDescription)")
            exit(1)
        }
    }

    /// 出力がバッファに溜まって「何も起きていない」ように見えるのを防ぐ。
    /// パイプ相手だと stdout はブロックバッファになるので、明示的に無バッファ化する。
    private static func say(_ text: String) {
        // ★ ここは必ず `print` を直に呼ぶ。以前ここが `say` を呼ぶ形に壊れて
        //   自己再帰 → スタックオーバーフローで SIGSEGV になり、**出力が 1 行も
        //   出ないまま exit 139** という「何も起きていないように見える」壊れ方をした。
        print(text)
        fflush(stdout)
    }

    /// 戻らない。結果を印字して exit する。
    static func run() -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        let id = Bundle.main.object(forInfoDictionaryKey: "SSTPTunnelBundleIdentifier") as? String
            ?? TunnelBundle.identifier
        let here = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        SystemExtensionActivationProbe.say("probe: extension=\(id)")
        SystemExtensionActivationProbe.say("probe: bundle=\(here)")
        // /Applications 判定は OS のエラーを待たずに自分で先に言う（原因が明確なので）。
        if !here.hasPrefix("/Applications/") {
            SystemExtensionActivationProbe.say("NOTE bundle は /Applications 配下ではない。"
                  + "OS は LOCATION で拒否する見込み（それでも要求は出して実測する）。")
        }

        let delegate = Delegate()
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: id, queue: .main)
        request.delegate = delegate
        OSSystemExtensionManager.shared.submitRequest(request)

        // デリゲートが exit する。応答が来ない場合を「成功」と読まないための上限。
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            SystemExtensionActivationProbe.say("TIMEOUT 30 秒応答なし。OS からの返答が無いこと自体が結果。")
            exit(2)
        }
        // ★ `RunLoop.main.run()` ではなく `dispatchMain()`。
        //   要求は `queue: .main`（DispatchQueue）で作っているので、main **dispatch queue**
        //   を回す必要がある。RunLoop で待つと asyncAfter のタイムアウトすら発火せず、
        //   「応答が無い」と「待ち方が間違っている」を区別できなくなる（実際に踏んだ）。
        withExtendedLifetime(delegate) { dispatchMain() }
    }
}

#endif
