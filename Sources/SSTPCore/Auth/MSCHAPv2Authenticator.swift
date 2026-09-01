// MSCHAPv2Authenticator.swift — W1-7b: CHAP (0xC223) with algorithm MS-CHAPv2 (0x81)。
//
// 一次資料:
//   - CHAP フレーム: RFC 1994 §4.1 — `code | identifier | length(2) | data`
//     Challenge/Response の data は `value-size(1) | value | name`。
//   - MS-CHAPv2: RFC 2759 §4（Response の 49 バイト構造）/ §5（Success）/ §6（Failure）/ §8（算法）。
//   - 移植元の形状照合: third_party/open-sstp-client @ 5f97511c
//       client/ppp/auth/MSCHAPV2Client.kt:23-44, 107-146
//       unit/ppp/auth/ChapField.kt:8-28
//
// 秘密の扱い（W1-7a）: `init` で `CredentialProvider.withSecret` を**ちょうど 1 回**呼び、
// 直後に `MSCHAPv2.ntPasswordHash` で 16 バイトの credential-equivalent な `NTHash` に落とす。
// 平文パスワードは以降存在しないが、派生値もセッション終了時まで保護対象である。
//
// リレーへの態度（CONTEXT §4.1 / §0）: 外側 TLS はリレーが終端するので、
// **Success の Authenticator Response を検証することがサーバ認証の全て**。ここを省くと
// 「TLS も通った・認証も通った」と表示しながら第三者に繋がっている状態が作れる。

import Foundation

public struct MSCHAPv2Authenticator: Authenticator, SensitiveStateClearable {
    public let pppProtocol: PPPProtocol = .chap

    /// MS-CHAPv2 の CHAP algorithm 値（LCP の Authentication-Protocol オプションで交渉される）。
    /// 交渉自体は LCP レーンの担当。ここは値の単一の出典として持つだけ。
    /// 出典は PPPCHAPAlgorithm（seam）。ここでは再定義せず転送する。
    public static let chapAlgorithm: UInt8 = PPPCHAPAlgorithm.msCHAPv2

    private var userNameBytes: [UInt8]
    private var ntHash: NTHash
    private let random: any RandomSource

    /// Challenge を受けて初めて確定する状態。`nil` のうちは Success/Failure を受理しない。
    private var pending: Pending?

    private struct Pending {
        var identifier: UInt8
        var authenticatorChallenge: [UInt8]
        var peerChallenge: [UInt8]
        var ntResponse: [UInt8]

        mutating func zeroize() {
            for i in authenticatorChallenge.indices { authenticatorChallenge[i] = 0 }
            for i in peerChallenge.indices { peerChallenge[i] = 0 }
            for i in ntResponse.indices { ntResponse[i] = 0 }
        }
    }

    public init(credentials: any CredentialProvider, random: any RandomSource) throws(AuthFailure) {
        self.userNameBytes = Array(credentials.username.utf8)
        self.random = random
        // 秘密に触るのはこの 1 回だけ。以降は credential-equivalent な NTHash で回す。
        do {
            self.ntHash = try credentials.withSecret { (secret: borrowing SecretBytes) -> NTHash in
                MSCHAPv2.ntPasswordHash(secret)
            }
        } catch {
            throw .credentialUnavailable
        }
    }

    public mutating func start() throws(AuthFailure) -> AuthStep? {
        // CHAP はピア（サーバ）が Challenge を送る側。こちらから先に出すものは無い。
        nil
    }

    public mutating func receive(_ payload: [UInt8]) throws(AuthFailure) -> AuthStep {
        let frame = try AuthFrame.parse(payload)
        switch frame.code {
        case Code.challenge:
            return try handleChallenge(identifier: frame.identifier, body: frame.body)
        case Code.success:
            guard self.pending != nil else {
                // 検証材料が無い状態の Success は受理しない（fail-closed）。
                throw .malformedFrame(reason: "Challenge の前に Success が来た")
            }
            guard self.pending?.identifier == frame.identifier else { return .ignore }
            return try handleSuccess(body: frame.body)
        case Code.failure:
            guard self.pending != nil else {
                throw .malformedFrame(reason: "Challenge の前に Failure が来た")
            }
            guard self.pending?.identifier == frame.identifier else { return .ignore }
            guard var spent = self.pending else { return .ignore }
            self.pending = nil
            spent.zeroize()
            throw Self.classifyFailure(body: frame.body)
        case Code.response:
            // クライアントが Response を受けることはない（サーバ役は実装しない）。
            throw .unexpectedCode(frame.code)
        default:
            throw .unexpectedCode(frame.code)
        }
    }

    // MARK: - Challenge → Response（RFC 2759 §4 / §8.1）

    private mutating func handleChallenge(identifier: UInt8, body: [UInt8]) throws(AuthFailure) -> AuthStep {
        // Do not leave a prior challenge's response alive while replacing it.
        if var previous = pending {
            self.pending = nil
            previous.zeroize()
        }
        // RFC 1994 §4.1: value-size(1) | value | name
        guard let valueSize = body.first else {
            throw .malformedFrame(reason: "Challenge に value-size が無い")
        }
        guard Int(valueSize) == 16 else {
            throw .malformedFrame(reason: "MS-CHAPv2 の Challenge は 16 バイト（got \(valueSize)）")
        }
        guard body.count >= 1 + 16 else {
            throw .malformedFrame(reason: "Challenge が短い（\(body.count)）")
        }
        let authenticatorChallenge = Array(body[1..<17])
        // name（サーバ名）は診断用途しかないので読み捨てる。

        let peerChallenge = try random.randomBytes(16)
        var ntResponse = MSCHAPv2.generateNTResponse(
            authenticatorChallenge: authenticatorChallenge,
            peerChallenge: peerChallenge,
            userName: userNameBytes,
            ntHash: ntHash)
        defer { for i in ntResponse.indices { ntResponse[i] = 0 } }

        // RFC 2759 §4: Peer-Challenge[16] | Reserved[8]=0 | NT-Response[24] | Flags[1]=0
        var value = [UInt8]()
        value.reserveCapacity(49)
        value += peerChallenge
        value += [UInt8](repeating: 0, count: 8)
        value += ntResponse
        value.append(0)
        precondition(value.count == 49)

        var responseBody = [UInt8]()
        responseBody.reserveCapacity(1 + 49 + userNameBytes.count)
        responseBody.append(UInt8(value.count))
        responseBody += value
        responseBody += userNameBytes

        pending = Pending(identifier: identifier,
                          authenticatorChallenge: authenticatorChallenge,
                          peerChallenge: peerChallenge,
                          ntResponse: ntResponse)

        return .send(AuthFrame.encode(code: Code.response, identifier: identifier, body: responseBody))
    }

    // MARK: - ★ Success → サーバ Authenticator Response の検証（RFC 2759 §5 / §8.7）★

    private mutating func handleSuccess(body: [UInt8]) throws(AuthFailure) -> AuthStep {
        // Drop the stored copy before mutating the local copy, otherwise
        // copy-on-write could leave the old response uncleared.
        guard var pending = self.pending else {
            throw .malformedFrame(reason: "Challenge の前に Success が来た")
        }
        self.pending = nil
        defer { pending.zeroize() }
        let received = try Self.extractAuthenticatorResponse(body)
        let expected = AuthenticatorResponse(computed: MSCHAPv2.generateAuthenticatorResponse(
            ntHash: ntHash,
            ntResponse: pending.ntResponse,
            peerChallenge: pending.peerChallenge,
            authenticatorChallenge: pending.authenticatorChallenge,
            userName: userNameBytes))

        // 唯一の比較経路。定数時間。一致しなければ**必ず中断**する。
        guard received.matches(expected) else { throw .serverAuthenticatorMismatch }

        var keys = MPPE.getMppeKeys(ntHash: ntHash, ntResponse: pending.ntResponse, isServer: false)
        // MPPEKeyPair takes ownership of the returned key values. Clear the
        // temporary tuple after that copy; copy-on-write keeps the returned
        // pair intact while its former local storage is scrubbed best-effort.
        defer {
            Self.zeroize(&keys.sendKey)
            Self.zeroize(&keys.recvKey)
        }
        let keyPair = MPPEKeyPair(sendKey: keys.sendKey, recvKey: keys.recvKey)
        return .succeeded(AuthSuccess(mppeKeys: keyPair))
    }

    /// RFC 2759 §5: Success の message は空白区切りのフィールド列で、`S=<40 hex>` を含む。
    /// 後続に `M=<message>` が付くことがある。
    static func extractAuthenticatorResponse(_ body: [UInt8]) throws(AuthFailure) -> AuthenticatorResponse {
        // ASCII 以外が混ざったフィールド列は信用しない（fail-closed）。
        for byte in body where byte < 0x20 || byte > 0x7E {
            throw .serverAuthenticatorMalformed(reason: "Success メッセージに非 ASCII バイトがある")
        }
        let fields = body.split(separator: UInt8(ascii: " "), omittingEmptySubsequences: true)
        for field in fields where field.count >= 2
            && field[field.startIndex] == UInt8(ascii: "S")
            && field[field.index(after: field.startIndex)] == UInt8(ascii: "=") {
            return try AuthenticatorResponse(validatingReceived: Array(field))
        }
        // ここに落ちるのが「S= を読まないまま成功にする」移植の分かれ道。**成功にしない。**
        throw .serverAuthenticatorMissing
    }

    // MARK: - Failure の分類（RFC 2759 §6: "E=<n> R=<0|1> C=<hex> V=3 M=<msg>"）

    static func classifyFailure(body: [UInt8]) -> AuthFailure {
        let text = String(decoding: body, as: UTF8.self)
        for field in text.split(separator: " ") where field.hasPrefix("E=") {
            guard let code = Int(field.dropFirst(2)) else { break }
            switch code {
            case 691: return .badCredentials(msChapError: 691)
            case 648: return .passwordExpired
            default:  return .serverReportedError(code: code)
            }
        }
        // fail-closed: 読めなくても「成功」や「無視」にはしない。
        return .badCredentials(msChapError: nil)
    }

    private enum Code {
        static let challenge: UInt8 = 1
        static let response: UInt8 = 2
        static let success: UInt8 = 3
        static let failure: UInt8 = 4
    }

    /// 診断用。ユーザー名の中身も challenge の値も出さない。
    public func redactedSummary() -> String {
        "MSCHAPv2(user.len=\(userNameBytes.count), pending=\(pending != nil))"
    }

    mutating func clearSensitiveState() {
        ntHash.zeroize()
        for i in userNameBytes.indices { userNameBytes[i] = 0 }
        if var pending = self.pending {
            self.pending = nil
            pending.zeroize()
        }
    }

    private static func zeroize(_ bytes: inout [UInt8]) {
        for index in bytes.indices {
            bytes[index] = 0
        }
    }
}

extension UInt8 {
    fileprivate init(ascii scalar: Unicode.Scalar) { self = UInt8(scalar.value) }
}
