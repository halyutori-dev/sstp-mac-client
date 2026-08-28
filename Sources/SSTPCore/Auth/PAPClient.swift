// PAPClient.swift — W1-6: PAP（PPP protocol 0xC023）。
//
// 一次資料: RFC 1334 §2.2 "Password Authentication Protocol"
//   Authenticate-Request: Code=1, Identifier, Length(2, big-endian),
//                         Peer-ID Length(1), Peer-Id, Passwd-Length(1), Password
//   Authenticate-Ack:     Code=2 [, Msg-Length(1), Message]
//   Authenticate-Nak:     Code=3 [, Msg-Length(1), Message]
// 移植元の形状確認: third_party/open-sstp-client @ 5f97511c
//   unit/ppp/auth/PAPFrame.kt:37-44（write の順序）/ client/ppp/auth/PAPClient.kt:32-44
//
// ★ D3（交渉不可）★
// PAP は平文パスワードをネットワークへ出す。CONTEXT §4.1 の実測どおり VPN Azure リレーは
// `*.vpnazure.net` の証明書で **TLS を終端している** ので、平文パスワードは
// 「サーバ」ではなく **第三者（リレー運営者）に渡る**。同じリレーに対する MS-CHAPv2 より
// 程度が悪いのではなく、種類が違う。したがって:
//
//   `PAPClient` は `PlaintextPasswordUse` なしでは **コンパイルできない**。
//   その型は `PAPConsent.grant(server:typedPhrase:)` からしか作れず（`init` は Seam.swift 内で
//   fileprivate）、`~Copyable` なので偽造も複製もできない。
//
// この「呼べなさ」は通常のテストケースにできない（compile 失敗はテストにならない）ので、
// `Tests/Fixtures/PAPGateFixture` の別パッケージが `swift build` の失敗で証明する。

import Foundation

public struct PAPClient: Authenticator {
    public let pppProtocol: PPPProtocol = .pap

    private let username: String
    private let credentials: any CredentialProvider
    private let identifier: UInt8
    /// 同意が紐づく接続先。診断に出しても安全（秘密ではない）。
    public let grantedForServer: String

    private enum Phase { case notSent, awaitingReply }
    private var phase: Phase = .notSent

    /// - Parameter consent: **D3 の capability。この引数があるから PAP が呼べる。**
    ///   `PAPConsent.grant` 以外からは作れない。
    /// - Parameter server: 今から実際に繋ぐ相手。`consent` の紐づけ先と一致しなければ拒否する
    ///   （W4-4b: 同意画面を出したあとで接続先が差し替わる経路を塞ぐ）。
    public init(consent: borrowing PlaintextPasswordUse,
                server: String,
                credentials: any CredentialProvider,
                identifier: UInt8) throws(AuthFailure) {
        guard consent.grantedForServer == server else {
            throw .consentServerMismatch(grantedFor: consent.grantedForServer, connectingTo: server)
        }
        self.grantedForServer = consent.grantedForServer
        self.username = credentials.username
        self.credentials = credentials
        self.identifier = identifier
    }

    public mutating func start() throws(AuthFailure) -> AuthStep? {
        let request: [UInt8]
        do {
            request = try buildAuthenticateRequest()
        } catch let failure as AuthFailure {
            throw failure
        } catch {
            // CredentialProvider の失敗（Keychain 不在など）。fail-closed。
            throw .credentialUnavailable
        }
        phase = .awaitingReply
        return .send(request)
    }

    public mutating func receive(_ payload: [UInt8]) throws(AuthFailure) -> AuthStep {
        let frame = try AuthFrame.parse(payload)
        guard frame.identifier == identifier else { return .ignore }
        switch frame.code {
        case Code.ack:
            // RFC 1334 §2.2.2: Message は任意。中身は診断にしか使えないので読み捨てる。
            // PAP には鍵導出が無いので MPPE 鍵は nil。
            return .succeeded(AuthSuccess(mppeKeys: nil))
        case Code.nak:
            throw .badCredentials(msChapError: nil)
        case Code.request:
            // クライアントが Request を受けることはない（サーバ役は実装しない）。
            throw .unexpectedCode(frame.code)
        default:
            throw .unexpectedCode(frame.code)
        }
    }

    // MARK: - フレーム組み立て

    private enum Code {
        static let request: UInt8 = 1
        static let ack: UInt8 = 2
        static let nak: UInt8 = 3
    }

    /// RFC 1334 §2.2.1 の Authenticate-Request。
    ///
    /// **ここが PAP の代価そのもの**: 戻り値の配列には平文パスワードが入る。Swift の配列は
    /// 呼び出し側に渡ってしまうのでこちらから消去できない。`SecretBytes` の借用は
    /// この関数の中だけで閉じ、パスワードを `String` に戻すことはしない。
    private func buildAuthenticateRequest() throws -> [UInt8] {
        let user = Array(username.utf8)
        guard user.count <= 255 else {
            throw AuthFailure.malformedFrame(reason: "Peer-ID が 255 バイトを超える（\(user.count)）")
        }
        return try credentials.withSecret { (secret: borrowing SecretBytes) throws -> [UInt8] in
            guard secret.count <= 255 else {
                throw AuthFailure.malformedFrame(reason: "Password が 255 バイトを超える")
            }
            return secret.withBytes { raw in
                var body = [UInt8]()
                body.reserveCapacity(1 + user.count + 1 + raw.count)
                body.append(UInt8(user.count))
                body += user
                body.append(UInt8(raw.count))
                body += Array(raw.bindMemory(to: UInt8.self))
                return AuthFrame.encode(code: Code.request, identifier: identifier, body: body)
            }
        }
    }

    /// 診断用。**パスワードも Peer-ID の長さ以外の中身も出さない。**
    public func redactedSummary() -> String {
        "PAP(id=\(identifier), user.len=\(username.utf8.count), server=\(grantedForServer))"
    }
}
