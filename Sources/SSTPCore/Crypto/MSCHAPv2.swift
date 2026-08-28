// MSCHAPv2.swift
//
// RFC 2759 (MS-CHAP-V2), §8.1-8.7, transcribed directly from the fetched
// RFC text (rfc-editor.org/rfc/rfc2759.txt, read in full for §8 and §9).
// SHA-1 comes from CryptoKit (Insecure.SHA1 -- "insecure" only in the
// sense that SHA-1 itself is deprecated for new designs; it is what the
// protocol specifies, so that's what must be computed here). MD4 and DES
// are hand-implemented elsewhere in this package since CryptoKit provides
// neither.

import Foundation
import CryptoKit

public enum MSCHAPv2 {

    // MARK: - §8.3 NtPasswordHash / §8.4 HashNtPasswordHash

    /// NtPasswordHash: MD4 over the password encoded as UTF-16LE, with NO
    /// terminating NUL. ("Only the password is hashed without including
    /// any terminating 0" -- RFC 2759 §8.3.)
    ///
    /// **W1-7a: this is the ONE AND ONLY function in `Sources/` that touches a
    /// secret directly.** Everything downstream works from the 16-byte
    /// `NTHash`, which is a non-secret intermediate. A Swift `String` is
    /// heap-allocated and cannot be reliably zeroed, so no password ever
    /// crosses this boundary as a `String`; `SecretBytes.withUTF16LEBytes`
    /// wipes its temporary buffer on the way out.
    ///
    /// The cardinality of this boundary (exactly one) is enforced
    /// mechanically by `SecretHygieneTests`' checked-in API-surface golden,
    /// not by a source grep (a grep is defeated by renaming the label).
    public static func ntPasswordHash(_ secret: borrowing SecretBytes) -> NTHash {
        NTHash(secret.withUTF16LEBytes { utf16le in
            MD4.hash(Array(utf16le.bindMemory(to: UInt8.self)))
        })
    }

    /// HashNtPasswordHash: MD4 over the 16-byte PasswordHash.
    /// Returns PasswordHashHash, the input to RFC 3079 key derivation.
    public static func hashNtPasswordHash(_ ntHash: NTHash) -> [UInt8] {
        MD4.hash(ntHash.bytes)
    }

    // MARK: - §8.2 ChallengeHash

    /// ChallengeHash: SHA1(PeerChallenge[16] || AuthenticatorChallenge[16] || UserName), first 8 bytes.
    public static func challengeHash(
        peerChallenge: [UInt8], authenticatorChallenge: [UInt8], userName: [UInt8]
    ) -> [UInt8] {
        precondition(peerChallenge.count == 16 && authenticatorChallenge.count == 16)
        var data = Data()
        data.append(contentsOf: peerChallenge)
        data.append(contentsOf: authenticatorChallenge)
        data.append(contentsOf: userName)
        let digest = Insecure.SHA1.hash(data: data)
        return Array(digest).prefix(8).map { $0 }
    }

    // MARK: - §8.6 DesEncrypt / §8.5 ChallengeResponse

    /// ChallengeResponse: PasswordHash zero-padded to 21 bytes, split into
    /// three 7-byte chunks, each DES-ECB-encrypting the 8-byte Challenge
    /// under the (parity-expanded) 7-byte chunk as key.
    public static func challengeResponse(challenge: [UInt8], ntHash: NTHash) -> [UInt8] {
        precondition(challenge.count == 8)
        var zPasswordHash = ntHash.bytes
        zPasswordHash.append(contentsOf: [UInt8](repeating: 0, count: 5)) // 16 -> 21
        var response = [UInt8]()
        for chunkStart in stride(from: 0, to: 21, by: 7) {
            let sevenRaw = Array(zPasswordHash[chunkStart..<(chunkStart + 7)])
            let key8 = DES.parityAdjust(sevenRaw)
            response.append(contentsOf: DES.encryptBlock(key: key8, block: challenge))
        }
        return response
    }

    // MARK: - §8.1 GenerateNTResponse

    public static func generateNTResponse(
        authenticatorChallenge: [UInt8], peerChallenge: [UInt8],
        userName: [UInt8], ntHash: NTHash
    ) -> [UInt8] {
        let challenge = challengeHash(
            peerChallenge: peerChallenge, authenticatorChallenge: authenticatorChallenge, userName: userName)
        return challengeResponse(challenge: challenge, ntHash: ntHash)
    }

    // MARK: - §8.7 GenerateAuthenticatorResponse

    private static let magic1: [UInt8] = [
        0x4D, 0x61, 0x67, 0x69, 0x63, 0x20, 0x73, 0x65, 0x72, 0x76,
        0x65, 0x72, 0x20, 0x74, 0x6F, 0x20, 0x63, 0x6C, 0x69, 0x65,
        0x6E, 0x74, 0x20, 0x73, 0x69, 0x67, 0x6E, 0x69, 0x6E, 0x67,
        0x20, 0x63, 0x6F, 0x6E, 0x73, 0x74, 0x61, 0x6E, 0x74,
    ]
    private static let magic2: [UInt8] = [
        0x50, 0x61, 0x64, 0x20, 0x74, 0x6F, 0x20, 0x6D, 0x61, 0x6B,
        0x65, 0x20, 0x69, 0x74, 0x20, 0x64, 0x6F, 0x20, 0x6D, 0x6F,
        0x72, 0x65, 0x20, 0x74, 0x68, 0x61, 0x6E, 0x20, 0x6F, 0x6E,
        0x65, 0x20, 0x69, 0x74, 0x65, 0x72, 0x61, 0x74, 0x69, 0x6F,
        0x6E,
    ]

    /// GenerateAuthenticatorResponse: returns the 42-octet ASCII string
    /// "S=" followed by 40 uppercase hex digits, per RFC 2759 §8.7.
    public static func generateAuthenticatorResponse(
        ntHash: NTHash, ntResponse: [UInt8], peerChallenge: [UInt8],
        authenticatorChallenge: [UInt8], userName: [UInt8]
    ) -> String {
        precondition(ntResponse.count == 24)
        let passwordHashHash = hashNtPasswordHash(ntHash)

        var d1 = Data()
        d1.append(contentsOf: passwordHashHash)
        d1.append(contentsOf: ntResponse)
        d1.append(contentsOf: magic1)
        let digest1 = Array(Insecure.SHA1.hash(data: d1)) // 20 bytes

        let challenge = challengeHash(
            peerChallenge: peerChallenge, authenticatorChallenge: authenticatorChallenge, userName: userName)

        var d2 = Data()
        d2.append(contentsOf: digest1)
        d2.append(contentsOf: challenge)
        d2.append(contentsOf: magic2)
        let digest2 = Array(Insecure.SHA1.hash(data: d2)) // 20 bytes

        let hex = digest2.map { String(format: "%02X", $0) }.joined()
        return "S=" + hex
    }

    // W1-7a: the old `utf16LEBytes(_ password: String)` helper is deliberately
    // GONE. It was a second way for a plaintext `String` password to reach the
    // crypto, bypassing `SecretBytes`. The UTF-16LE encoding now lives only in
    // `SecretBytes.withUTF16LEBytes` (Seam.swift), which zeroes its scratch
    // buffer; `SecretHygieneTests` pins that encoding THROUGH `ntPasswordHash`
    // rather than against a copy of the conversion.
}
