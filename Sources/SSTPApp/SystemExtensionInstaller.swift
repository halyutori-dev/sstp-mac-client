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
import SSTPCore
import SSTPMacIdentity

@MainActor
final class SystemExtensionInstaller: NSObject, ObservableObject {

    /// 拡張の bundle ID。Info.plist の `SSTPTunnelBundleIdentifier` と**同じ値**を
    /// ソースにも書かずに済むよう、バンドルから読む（2 箇所に書くとドリフトする）。
    /// `nonisolated`: `Bundle.main` の読み取りだけなので隔離の外から呼んで安全。
    /// デリゲート（nonisolated）から参照するため明示する。
    nonisolated static var tunnelBundleIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SSTPTunnelBundleIdentifier") as? String
            ?? TunnelBundle.identifier
    }

    enum Phase: Equatable {
        case idle
        case submitted
        /// ★ 送信済みだが、人が System Settings で承認するまで有効にならない。
        case awaitingUserApproval
        case activated(version: String)
        /// 起動時の問い合わせで**既に入っている**ことが分かった状態。
        /// 「未インストール」と出したままにすると嘘になる（実測で踏んだ）。
        case alreadyInstalled(version: String, enabled: Bool)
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

    /// ★ 起動時に**実際に入っているか**を OS に問い合わせる。
    ///   これをやらないと、拡張がインストール済みでも UI は「未インストール」と
    ///   表示し続ける（初期値が .idle なので）。表示が実態と食い違うのは嘘。
    func refreshInstalledState() {
        let id = Self.tunnelBundleIdentifier
        let request = OSSystemExtensionRequest.propertiesRequest(
            forExtensionWithIdentifier: id, queue: .main)
        request.delegate = self
        note("インストール状態を問い合わせ: \(id)")
        OSSystemExtensionManager.shared.submitRequest(request)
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

    /// `propertiesRequest` の結果。**空配列は「入っていない」**なので、
    /// 「応答が来た」を「入っている」と読み替えない。
    nonisolated func request(_ request: OSSystemExtensionRequest,
                            foundProperties properties: [OSSystemExtensionProperties]) {
        // 自分の bundle ID のものだけを見る。
        // ★ `OSSystemExtensionProperties` は非 Sendable なので、隔離を越える前に
        //   **Sendable な値だけ**を取り出す。オブジェクトを持ち越そうとすると
        //   Swift 6 がデータ競合として弾く（実測）。
        let id = Self.tunnelBundleIdentifier
        // ★ `propertiesRequest` は同じ bundle ID の**staged 版を複数**返す
        //   （再起動待ちの古い版が残る）。`.first` を取ると古い版を拾い、
        //   実際は 0.5.0 が有効なのに「無効 0.1.0」と表示する（実測で踏んだ。
        //   `build-app.sh` の版比較でも同型のバグを踏んだ）。
        //   ⇒ **有効なもの／承認待ちのものを優先**し、無ければ最後のものを使う。
        let mine = properties.filter { $0.bundleIdentifier == id }
        let chosen = mine.first(where: { $0.isEnabled })
            ?? mine.first(where: { $0.isAwaitingUserApproval })
            ?? mine.last
        let found: (version: String, enabled: Bool, awaiting: Bool, total: Int)? =
            chosen.map {
                ("\($0.bundleShortVersion)/\($0.bundleVersion)",
                 $0.isEnabled, $0.isAwaitingUserApproval, mine.count)
            }
        MainActor.assumeIsolated {
            guard let f = found else {
                note("問い合わせ結果: インストールされていない（properties に該当なし）")
                return
            }
            // 何件返ってきたかも出す。1 件だと思い込むと上の取り違えが再発する。
            note("問い合わせ結果: \(f.total) 件のうち採用 \(f.version) enabled=\(f.enabled) awaiting=\(f.awaiting)")
            if f.awaiting {
                phase = .awaitingUserApproval
            } else {
                phase = .alreadyInstalled(version: f.version, enabled: f.enabled)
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
