// PeerCertificateSource.swift — W1-9 / 決定 D2: TLS ピアの leaf 証明書 DER の取得。
//
// ★ D2（プランの裁定。破ってはならない）
//   leaf DER は
//     `sec_protocol_metadata_access_peer_certificate_chain`
//       → `sec_certificate_copy_ref`
//       → `SecCertificateCopyData`
//   の 3 段で取得する。
//   **TLS の検証ブロックを差し込む API（`sec_protocol_options_set_verify_…`）の使用は禁止。**
//   素朴な実装はそこで `complete(true)` を返し、**外側 TLS の信頼評価を丸ごと無効化する**
//   （= リレーの偽証明書でも通る）。禁止は source-scan pin で機械的に強制している
//   （`Tests/SSTPCoreTests/SSTP/CallConnectedTests.swift`
//     の `testForbiddenVerifyBlockAPIAppearsNowhereUnderSources`）。
//   **その pin は文字列一致なので、禁止 API の名前を `Sources/` 側のコメントに書いてはならない**
//   （自分の pin が自分で赤くなる）。名前を知りたい場合は上記テストを読むこと。
//
// ★ C4 + N10（一次資料で確認。この経路の失敗はサーバ側からは診断されない）
//   SoftEther の `CALL_CONNECTED` ハンドラは
//   `sstp-reference-trees/softether-5x/src/Cedar/Proto_SSTP.c:250-260`
//   （pin 84069c1238bcd53822a930a292560f58266958e6）で
//     `s->Status = SSTP_SERVER_STATUS_ESTABLISHED;` を代入するだけであり、
//   Crypto Binding 属性を**一切検証しない**（同ファイル全文に binding を探す
//   `SstpFindAttribute` の呼び出しは無い）。
//   → cert hash が間違っていても SoftEther は接続を続ける。**サーバは何も教えてくれない。**
//   それでもバイト正しく送るのは Windows RRAS 相互運用のためだが、
//   **RRAS 相互運用は MVP のスコープ外**（N10: ローカルオラクルも本番もどちらも SoftEther
//   なので「両方緑でも証人は 1 人」）。ここが壊れていることは MVP のテストでは検出できない。
//
// テスト可能性: unit テストには生きた TLS 接続が無いため、DER の供給を
// `PeerCertificateSource` として注入可能にし、組み立て（W1-9）は固定 DER で検証する。
// 下の Security.framework 実装は **コンパイル検証のみ**（実接続での動作は W2/W5 の実機検証待ち）。

import Foundation
import Security

/// TLS ピアの **leaf 証明書 DER** の供給元。
public protocol PeerCertificateSource {
    /// leaf（= チェーンの先頭）の DER バイト列。取得できない場合は throw すること。
    /// **空配列やゼロ埋めを返して「成功」にしてはならない**（fail-closed）。
    func leafCertificateDER() throws -> [UInt8]
}

public enum PeerCertificateSourceError: Error, Equatable {
    /// `sec_protocol_metadata_access_peer_certificate_chain` が false を返した
    /// （ピア証明書にアクセスできない）。
    case certificateChainUnavailable
    /// チェーンが空だった。
    case emptyCertificateChain
    /// `SecCertificateCopyData` が nil を返した。
    case certificateDataUnavailable
}

/// D2 の承認された実装。`sec_protocol_metadata_t` は TLS ハンドシェイク完了後の
/// メタデータで、lane D（トランスポート）が
/// `NWProtocolTLS.Metadata.securityProtocolMetadata` から取り出して渡す。
///
/// この型は **OS 既定の信頼評価に一切手を触れない**（検証を上書きする API を使わない）ので、
/// 不正な証明書のホストではハンドシェイク自体が失敗する。その負のテストは
/// 実ネットワークが必要なため W2 の統合検証側で行う（ここでは検証できない）。
public struct SecProtocolPeerCertificateSource: PeerCertificateSource {

    private let metadata: sec_protocol_metadata_t

    public init(metadata: sec_protocol_metadata_t) {
        self.metadata = metadata
    }

    public func leafCertificateDER() throws -> [UInt8] {
        // ブロックは同期的に 0 回以上呼ばれる。可変状態は参照で持ち回す。
        final class Collector {
            var chain: [[UInt8]] = []
        }
        let collector = Collector()

        let accessible = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            // D2 の 2 段目と 3 段目。`…copy_ref` は Swift では `Unmanaged` で返る
            // （名前が copy = +1 なので、`takeRetainedValue()` で所有権を引き受ける。
            //  `takeUnretainedValue()` にすると 1 リーク）。
            let secCertificate = sec_certificate_copy_ref(certificate).takeRetainedValue()
            let data = SecCertificateCopyData(secCertificate) as Data
            collector.chain.append([UInt8](data))
        }

        guard accessible else { throw PeerCertificateSourceError.certificateChainUnavailable }
        guard let leaf = collector.chain.first else {
            throw PeerCertificateSourceError.emptyCertificateChain
        }
        guard !leaf.isEmpty else { throw PeerCertificateSourceError.certificateDataUnavailable }
        return leaf
    }
}
