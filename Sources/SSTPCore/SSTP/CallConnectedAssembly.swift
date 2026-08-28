// CallConnectedAssembly.swift — W1-9: `SSTP_MSG_CALL_CONNECTED`(112 バイト) の組み立て。
//
// 暗号そのもの（HLAK / CMK / CMAC / 112 バイトのレイアウト）は
// `Crypto/SSTPCryptoBinding.swift` に既にあり、RFC 3079 §3.5.3 の公式ベクタと
// 実 C リファレンス（`sstp-cmac.c` の実出力）で pin されている。**作り直さない。**
// ここが所有するのは**未着手だった配線**:
//   ① ACK の bitmask（N5: 可変）から hash protocol を決める
//   ② TLS ピアの leaf 証明書 DER（D2 の 3 段で取得）をハッシュして cert hash 欄に入れる
//   ③ MAC 欄 [80,112) をゼロにしたバッファ上で CMAC を計算し、その MAC を書き戻す
//
// C4 / N10 は `PeerCertificateSource.swift` の冒頭に記録した
// （**SoftEther は Crypto Binding を検証しないので、ここの誤りはサーバ側から診断されない**。
//   バイト正しく送るのは RRAS 相互運用のためで、それは MVP のスコープ外）。
//
// PAP の場合: [MS-SSTP] の HLAK は「内側の認証方式が導出した鍵」であり、PAP には鍵が無い。
// 移植元（MIT の Open-SSTP-Client `client/SstpClietnt.kt` の `sendCallConnected`）は
// PAP のとき HLAK を 32 バイトのゼロにしている。呼び出し側（認証レーン）が
// 16 バイトのゼロ鍵を 2 本渡すことで同じ結果になる。この型は方式を知らない。

import Foundation
import CryptoKit

public enum CallConnectedAssemblyError: Error, Equatable {
    case emptyLeafCertificate
    case malformedNonce(length: Int)
    case malformedMPPEKey(length: Int)
}

public enum CallConnectedAssembly {

    /// `CALL_CONNECTED` の 112 バイトを組む。
    ///
    /// - Parameters:
    ///   - request: `CALL_CONNECT_ACK` が運んできた Crypto Binding Request（nonce + bitmask）。
    ///   - certificateSource: D2 の注入点。実接続では `SecProtocolPeerCertificateSource`。
    ///   - mppeSendKey/mppeRecvKey: **ローカル側視点**の MPPE 鍵（各 16 バイト）。
    ///     送受の入れ替えは `SSTPCryptoBinding.hlak` が `isServer` に応じて行う。
    public static func build(
        request: CryptoBindingRequest,
        certificateSource: some PeerCertificateSource,
        mppeSendKey: [UInt8],
        mppeRecvKey: [UInt8],
        isServer: Bool = false
    ) throws -> [UInt8] {
        // ① N5: 受信 bitmask に従う。既知ビットが無ければ fail-closed。
        let hashProtocol = try request.requireHashProtocol()

        guard request.nonce.count == SSTPWire.nonceLength else {
            throw CallConnectedAssemblyError.malformedNonce(length: request.nonce.count)
        }
        guard mppeSendKey.count == 16 else {
            throw CallConnectedAssemblyError.malformedMPPEKey(length: mppeSendKey.count)
        }
        guard mppeRecvKey.count == 16 else {
            throw CallConnectedAssemblyError.malformedMPPEKey(length: mppeRecvKey.count)
        }

        // ② leaf DER → cert hash。取得失敗は伝播させる（ゼロ埋めで送らない）。
        let der = try certificateSource.leafCertificateDER()
        guard !der.isEmpty else { throw CallConnectedAssemblyError.emptyLeafCertificate }
        let certHash = digest(der, using: hashProtocol)

        // ③ MAC 欄をゼロにしたバッファ上で CMAC を計算してから書き戻す。
        let zeroed = SSTPCryptoBinding.buildCallConnectedMessage(
            nonce: request.nonce, certHash: certHash,
            hashProtocol: hashProtocol, compoundMac: nil)
        let mac = SSTPCryptoBinding.computeCompoundMac(
            mppeSendKey: mppeSendKey, mppeRecvKey: mppeRecvKey, isServer: isServer,
            callConnectedMessageWithZeroedMac: zeroed, hashProtocol: hashProtocol)
        return SSTPCryptoBinding.buildCallConnectedMessage(
            nonce: request.nonce, certHash: certHash,
            hashProtocol: hashProtocol, compoundMac: mac)
    }

    /// 証明書ハッシュ。長さは方式に一致する（SHA-1 20 / SHA-256 32）。
    /// ワイヤ上は 32 バイト欄にゼロ padding される（`buildCallConnectedMessage` が行う）。
    static func digest(_ bytes: [UInt8],
                       using hashProtocol: SSTPCryptoBinding.HashProtocol) -> [UInt8] {
        switch hashProtocol {
        case .sha1:
            return Array(Insecure.SHA1.hash(data: Data(bytes)))
        case .sha256:
            return Array(SHA256.hash(data: Data(bytes)))
        }
    }
}
