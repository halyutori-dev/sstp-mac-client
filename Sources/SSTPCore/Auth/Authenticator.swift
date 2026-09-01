// Authenticator.swift — W1-6: 認証の seam。
//
// PPP の認証プロトコルは「開始する / フレームを 1 つ受け取る / 成功 か 型付き失敗」に還元できる。
// ここを 1 本にしておくと、PAP（W1-6）と MS-CHAPv2（W1-7b）が同じ配線で扱えて、
// **どちらへ進むかを決めるのが LCP の交渉結果だけになる**（＝勝手なダウングレードが起きない）。
//
// 設計の理由（D3 / CONTEXT §0）:
//   VPN Azure リレーは TLS を終端するのでハンドシェイクを平文で読める。
//   よって「認証方式の選択」はセキュリティ上の選択であり、コードが暗黙に決めてよいものではない。
//   `AuthSession` は認証器をちょうど 1 つ持ち、失敗したら latch して終わる。

import Foundation

/// RFC 3079 の MasterSendKey / MasterReceiveKey（各 16 バイト）。
/// これ自体は秘密材料だが、パスワードではない（W1-9 が HLAK を作るのに使う）。
public struct MPPEKeyPair: Sendable, Equatable {
    // These are credential-derived secrets, not ordinary protocol metadata.
    // Keep mutable local storage so the owning session can erase it when the
    // last protocol use is complete. Copies made by crypto/framework APIs are
    // outside this type's ability to erase and are not claimed to be cleared.
    private var sendStorage: [UInt8]
    private var recvStorage: [UInt8]

    public var sendKey: [UInt8] { sendStorage }
    public var recvKey: [UInt8] { recvStorage }

    public init(sendKey: [UInt8], recvKey: [UInt8]) {
        precondition(sendKey.count == 16 && recvKey.count == 16, "MPPE 鍵は各 16 バイト")
        self.sendStorage = sendKey
        self.recvStorage = recvKey
    }

    mutating func zeroize() {
        for i in sendStorage.indices { sendStorage[i] = 0 }
        for i in recvStorage.indices { recvStorage[i] = 0 }
    }
}

public struct AuthSuccess: Sendable, Equatable {
    /// MS-CHAPv2 なら MPPE 鍵、**PAP なら nil**。
    /// PAP では HLAK が作れないので W1-9 の crypto binding は別経路になる。
    public let mppeKeys: MPPEKeyPair?
    public init(mppeKeys: MPPEKeyPair?) { self.mppeKeys = mppeKeys }
}

/// 認証の失敗。**すべて「中断」を意味する**。回復可能な失敗という概念をここに置かない
/// （置くと自動リトライ＝自動ダウングレードの足場になる）。
public enum AuthFailure: Error, Equatable, Sendable {
    /// 資格情報が違う。PAP の Nak / MS-CHAPv2 の `E=691`。
    case badCredentials(msChapError: Int?)
    /// MS-CHAPv2 `E=648`。パスワード変更は MVP 外（ユーザーに促す）。
    case passwordExpired
    /// 上記以外の `E=<n>`。分類せずコードごと持ち上げる（fail-closed）。
    case serverReportedError(code: Int)

    // --- サーバ Authenticator Response の検証（W1-7b の核心）。
    //     この 4 つはどれも「リレーがなりすましている可能性」を意味するので必ず中断する。
    /// Success パケットに `S=` が無い。
    case serverAuthenticatorMissing
    /// `S=` の長さが 42 バイト（"S=" + 40 hex）でない。
    case serverAuthenticatorMalformed(reason: String)
    /// `S=` の値が自分の計算と一致しない（大文字小文字違いも含む）。
    case serverAuthenticatorMismatch

    case malformedFrame(reason: String)
    case unexpectedCode(UInt8)
    case credentialUnavailable
    /// D3/W4-4b: 同意は接続先に紐づく。接続先が変わったら同意は無効。
    case consentServerMismatch(grantedFor: String, connectingTo: String)
    /// 一度終了したセッションへの入力（黙って再開しない）。
    case sessionAlreadyTerminated
    case randomSourceFailed(status: Int32)
}

/// 認証器が返す次の一手。
public enum AuthStep: Sendable, Equatable {
    /// この PPP ペイロードを送る（`FF 03 <proto>` の封筒は `PPPEnvelope.encode` が付ける）。
    case send([UInt8])
    /// 自分宛でないフレーム（Identifier 不一致など）。捨てて待ち続ける。
    case ignore
    case succeeded(AuthSuccess)
}

/// PPP の 1 認証プロトコル。
public protocol Authenticator {
    /// このプロトコルを運ぶ PPP プロトコル番号（PAP=0xC023 / CHAP=0xC223）。
    var pppProtocol: PPPProtocol { get }
    /// 自分から先に送るプロトコルなら最初のフレーム、ピア主導なら nil。
    mutating func start() throws(AuthFailure) -> AuthStep?
    /// 受信した PPP ペイロード（封筒を外した後）を 1 つ処理する。
    mutating func receive(_ payload: [UInt8]) throws(AuthFailure) -> AuthStep
}

/// Internal lifecycle hook for authenticators that retain derived credential
/// material. It is intentionally not part of the public protocol surface.
protocol SensitiveStateClearable: Authenticator {
    mutating func clearSensitiveState()
}

// MARK: - 共通のフレームヘッダ読み取り

enum AuthFrame {
    /// `code / identifier / length(2)` を読み、length フィールドが宣言どおりであることを確かめる。
    /// N1 の上限は封筒側（`PPPEnvelope`）が持つのでここでは扱わない。
    static func parse(_ payload: [UInt8]) throws(AuthFailure) -> (code: UInt8, identifier: UInt8, body: [UInt8]) {
        guard payload.count >= 4 else {
            throw .malformedFrame(reason: "4 バイト未満（\(payload.count)）")
        }
        let declared = Int(UInt16(payload[2]) << 8 | UInt16(payload[3]))
        guard declared >= 4 else {
            throw .malformedFrame(reason: "length フィールドが 4 未満（\(declared)）")
        }
        guard declared <= payload.count else {
            throw .malformedFrame(reason: "length \(declared) が実バイト数 \(payload.count) を超える")
        }
        return (payload[0], payload[1], Array(payload[4..<declared]))
    }

    /// `code / identifier / length(2) + body` を組み立てる。
    static func encode(code: UInt8, identifier: UInt8, body: [UInt8]) -> [UInt8] {
        let length = UInt16(4 + body.count)
        return [code, identifier, UInt8(length >> 8), UInt8(length & 0xFF)] + body
    }
}
