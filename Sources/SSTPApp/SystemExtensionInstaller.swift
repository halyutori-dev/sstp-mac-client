// SystemExtensionInstaller.swift — W0-2。コンテナアプリ側から
// `com.ratrun.sstpclient.tunnel` を有効化する経路。
//
// ★ これは「インストールする側」の権限を使う。`com.apple.developer.system-extension.install`
//   を持つのはコンテナアプリだけで、拡張側は持たない（profile の実測とも一致）。
//
// ★ 有効化には **macOS の承認ダイアログ**（System Settings > 一般 > ログイン項目と機能拡張）
//   が必ず挟まる。人が押すまで完了しない。だから「送信した」を「有効になった」と
//   表示してはいけない。`requestNeedsUserApproval` を独立した状態として持つ。
//
// ★ アプリが `/Applications` に無いと `unsupportedParentBundleLocation` で失敗する
//   （一次資料で確認）。エラーを汎用文言に丸めず、この症状をそのまま名指しする。

import Foundation
import SystemExtensions
import os

@MainActor
final class SystemExtensionInstaller: NSObject, ObservableObject {

    /// 拡張の bundle ID。Info.plist の `SSTPTunnelBundleIdentifier` と**同じ値**を
    /// ソースにも書かずに済むよう、バンドルから読む（2 箇所に書くとドリフトする）。
    static var tunnelBundleIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SSTPTunnelBundleIdentifier") as? String
            ?? "com.ratrun.sstpclient.tunnel"
    }

    enum Phase: Equatable {
        case idle
        case submitted
        /// ★ 送信済みだが、人が System Settings で承認するまで有効にならない。
        case awaitingUserApproval
        case activated(version: String)
        case failed(code: String, detail: String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var log: [String] = []

    private static let logger = Logger(subsystem: "com.ratrun.sstpclient", category: "sysex")

    private func note(_ s: String) {
        log.append(s)
        if log.count > 40 { log.removeFirst(log.count - 40) }
        Self.logger.notice("\(s, privacy: .public)")
    }

    /// アプリが `/Applications` 配下に在るか。ここが false のまま送信すると必ず失敗する
    /// ので、送信前に自分で判定して理由を先に出す（OS のエラーを待たない）。
    var isInInstallableLocation: Bool {
        Bundle.main.bundleURL.resolvingSymlinksInPath().path.hasPrefix("/Applications/")
    }

    func activate() {
        guard case .activated = phase else { return submit() }
        submit()
    }

    private func submit() {
        let id = Self.tunnelBundleIdentifier
        if !isInInstallableLocation {
            let where_ = Bundle.main.bundleURL.deletingLastPathComponent().path
            phase = .failed(code: "LOCATION",
                            detail: "App が /Applications にありません（現在: \(where_)）。"
                                  + "システム拡張は /Applications 配下の App からしか有効化できません。")
            note("送信を中止: /Applications 配下ではない (\(where_))")
            return
        }
        note("有効化を要求: \(id)")
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: id, queue: .main)
        request.delegate = self
        phase = .submitted
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func deactivate() {
        let id = Self.tunnelBundleIdentifier
        note("無効化を要求: \(id)")
        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: id, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }
}

// デリゲートは SDK 側が並行性注釈を持たないので nonisolated で受け、
// `queue: .main` を渡してあることを根拠に MainActor へ入る。
extension SystemExtensionInstaller: OSSystemExtensionRequestDelegate {

    nonisolated func request(_ request: OSSystemExtensionRequest,
                            actionForReplacingExtension existing: OSSystemExtensionProperties,
                            withExtension ext: OSSystemExtensionProperties)
    -> OSSystemExtensionRequest.ReplacementAction {
        let from = existing.bundleShortVersion
        let to = ext.bundleShortVersion
        MainActor.assumeIsolated {
            note("既存の拡張を置き換える: \(from) → \(to)")
        }
        return .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        MainActor.assumeIsolated {
            phase = .awaitingUserApproval
            note("★ System Settings > 一般 > ログイン項目と機能拡張 で承認してください。"
                 + "人が承認するまで有効になりません。")
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest,
                            didFinishWithResult result: OSSystemExtensionRequest.Result) {
        MainActor.assumeIsolated {
            switch result {
            case .completed:
                phase = .activated(version: "—")
                note("有効化が完了した")
            case .willCompleteAfterReboot:
                // 「完了」と混ぜない。再起動まで実際には動いていない。
                phase = .failed(code: "REBOOT",
                                detail: "再起動後に有効になります（まだ動いていません）。")
                note("再起動後に完了する")
            @unknown default:
                phase = .failed(code: "UNKNOWN_RESULT", detail: "未知の結果: \(result.rawValue)")
                note("未知の結果: \(result.rawValue)")
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        // OSSystemExtensionError を名前で出す。汎用文言に丸めると原因が消える。
        let code: String
        if let e = error as? OSSystemExtensionError {
            switch e.code {
            case .unsupportedParentBundleLocation: code = "LOCATION（/Applications 配下ではない）"
            case .missingEntitlement:              code = "MISSING_ENTITLEMENT"
            case .validationFailed:                code = "VALIDATION_FAILED（署名か Info.plist）"
            case .authorizationRequired:           code = "AUTHORIZATION_REQUIRED"
            case .extensionNotFound:               code = "EXTENSION_NOT_FOUND（実行ファイル名 = bundle ID か確認）"
            case .codeSignatureInvalid:            code = "CODE_SIGNATURE_INVALID"
            case .forbiddenBySystemPolicy:         code = "FORBIDDEN_BY_SYSTEM_POLICY（notarize 未了の可能性）"
            case .requestCanceled:                 code = "REQUEST_CANCELED"
            case .requestSuperseded:               code = "REQUEST_SUPERSEDED"
            case .duplicateExtensionIdentifer:     code = "DUPLICATE_IDENTIFIER"
            case .unknownExtensionCategory:        code = "UNKNOWN_CATEGORY"
            case .extensionMissingIdentifier:      code = "MISSING_IDENTIFIER"
            case .unknown:                         code = "UNKNOWN"
            @unknown default:                      code = "OTHER(\(e.code.rawValue))"
            }
        } else {
            code = "NON_SYSEX_ERROR"
        }
        MainActor.assumeIsolated {
            phase = .failed(code: code, detail: error.localizedDescription)
            note("失敗: \(code) — \(error.localizedDescription)")
        }
    }
}
