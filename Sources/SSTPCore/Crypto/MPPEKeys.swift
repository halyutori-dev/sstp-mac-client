// MPPEKeys.swift
//
// RFC 3079 §3.4 (Key Derivation Functions) and §3.5 (Sample Key
// Derivations), transcribed directly from the fetched RFC text
// (rfc-editor.org/rfc/rfc3079.txt). This is the MS-CHAP-2-credentials
// branch of RFC 3079 (its §3, "Deriving Session Keys from MS-CHAP-2
// Credentials" -- confirmed by reading the RFC's own table of contents,
// not assumed from the older MS-CHAP-v1 §2).
//
// getMppeKeys implements RFC 3079 section 3.4, so that it
// can be pinned against that C reference's own compiled output as an
// implementation-parity check independent of the RFC vectors.

import Foundation
import CryptoKit

public enum MPPE {

    // MARK: - §3.4 GetMasterKey

    private static let masterKeyMagic1: [UInt8] = [
        0x54, 0x68, 0x69, 0x73, 0x20, 0x69, 0x73, 0x20, 0x74,
        0x68, 0x65, 0x20, 0x4d, 0x50, 0x50, 0x45, 0x20, 0x4d,
        0x61, 0x73, 0x74, 0x65, 0x72, 0x20, 0x4b, 0x65, 0x79,
    ]

    /// GetMasterKey(PasswordHashHash[16], NTResponse[24]) -> MasterKey[16]
    /// = first 16 bytes of SHA1(PasswordHashHash || NTResponse || Magic1).
    public static func getMasterKey(passwordHashHash: [UInt8], ntResponse: [UInt8]) -> [UInt8] {
        precondition(passwordHashHash.count == 16 && ntResponse.count == 24)
        var data = Data()
        defer { zeroize(&data) }
        data.append(contentsOf: passwordHashHash)
        data.append(contentsOf: ntResponse)
        data.append(contentsOf: masterKeyMagic1)
        var digest = Array(Insecure.SHA1.hash(data: data)) // 20 bytes
        defer { zeroize(&digest) }
        return Array(digest.prefix(16))
    }

    // MARK: - §3.4 GetAsymmetricStartKey

    private static let magic2: [UInt8] = [
        0x4f, 0x6e, 0x20, 0x74, 0x68, 0x65, 0x20, 0x63, 0x6c, 0x69,
        0x65, 0x6e, 0x74, 0x20, 0x73, 0x69, 0x64, 0x65, 0x2c, 0x20,
        0x74, 0x68, 0x69, 0x73, 0x20, 0x69, 0x73, 0x20, 0x74, 0x68,
        0x65, 0x20, 0x73, 0x65, 0x6e, 0x64, 0x20, 0x6b, 0x65, 0x79,
        0x3b, 0x20, 0x6f, 0x6e, 0x20, 0x74, 0x68, 0x65, 0x20, 0x73,
        0x65, 0x72, 0x76, 0x65, 0x72, 0x20, 0x73, 0x69, 0x64, 0x65,
        0x2c, 0x20, 0x69, 0x74, 0x20, 0x69, 0x73, 0x20, 0x74, 0x68,
        0x65, 0x20, 0x72, 0x65, 0x63, 0x65, 0x69, 0x76, 0x65, 0x20,
        0x6b, 0x65, 0x79, 0x2e,
    ]
    private static let magic3: [UInt8] = [
        0x4f, 0x6e, 0x20, 0x74, 0x68, 0x65, 0x20, 0x63, 0x6c, 0x69,
        0x65, 0x6e, 0x74, 0x20, 0x73, 0x69, 0x64, 0x65, 0x2c, 0x20,
        0x74, 0x68, 0x69, 0x73, 0x20, 0x69, 0x73, 0x20, 0x74, 0x68,
        0x65, 0x20, 0x72, 0x65, 0x63, 0x65, 0x69, 0x76, 0x65, 0x20,
        0x6b, 0x65, 0x79, 0x3b, 0x20, 0x6f, 0x6e, 0x20, 0x74, 0x68,
        0x65, 0x20, 0x73, 0x65, 0x72, 0x76, 0x65, 0x72, 0x20, 0x73,
        0x69, 0x64, 0x65, 0x2c, 0x20, 0x69, 0x74, 0x20, 0x69, 0x73,
        0x20, 0x74, 0x68, 0x65, 0x20, 0x73, 0x65, 0x6e, 0x64, 0x20,
        0x6b, 0x65, 0x79, 0x2e,
    ]
    private static let shsPad1 = [UInt8](repeating: 0x00, count: 40)
    private static let shsPad2 = [UInt8](repeating: 0xf2, count: 40)

    /// GetAsymmetricStartKey(MasterKey[16], sessionKeyLength, isSend, isServer)
    /// = first `sessionKeyLength` bytes of
    ///   SHA1(MasterKey || SHSpad1[40] || magic(isSend,isServer)[84] || SHSpad2[40])
    /// where magic = Magic3 if (isSend==isServer) else Magic2 -- i.e.
    ///   isSend=T,isServer=T -> Magic3   isSend=T,isServer=F -> Magic2
    ///   isSend=F,isServer=T -> Magic2   isSend=F,isServer=F -> Magic3
    public static func getAsymmetricStartKey(
        masterKey: [UInt8], sessionKeyLength: Int, isSend: Bool, isServer: Bool
    ) -> [UInt8] {
        precondition(masterKey.count == 16)
        let magic: [UInt8]
        if isSend {
            magic = isServer ? magic3 : magic2
        } else {
            magic = isServer ? magic2 : magic3
        }
        var data = Data()
        defer { zeroize(&data) }
        data.append(contentsOf: masterKey)
        data.append(contentsOf: shsPad1)
        data.append(contentsOf: magic)
        data.append(contentsOf: shsPad2)
        var digest = Array(Insecure.SHA1.hash(data: data)) // 20 bytes
        defer { zeroize(&digest) }
        precondition(sessionKeyLength <= 20)
        return Array(digest.prefix(sessionKeyLength))
    }

    // MARK: - sstp_chap_mppe_get() equivalent

    /// Implements RFC 3079 section 3.4 (GetMasterKey / GetAsymmetricStartKey).
    /// `sstp-chap.c` (GPL-2.0-or-later) is used ONLY as a read-only output oracle.
    /// derives MasterKey from it and `ntResponse`, then derives the 16-byte
    /// (128-bit / MPPE-128) send and receive session start keys.
    ///
    /// NOTE on the `isServer` flag wiring: sstp-chap.c's own flag logic
    /// only ever ORs in SSTP_CHAP_SENDING (never SSTP_CHAP_SERVER) inside
    /// this function, regardless of the `server` argument's boolean
    /// value being used as that OR condition -- i.e. upstream's own
    /// server-mode path ORs "sending" into both keys' flags, which would
    /// make send==recv. That path is dead code in a client-only tool and
    /// is NOT reproduced here; this function instead takes `isServer`
    /// literally, matching the RFC 3079 GetAsymmetricStartKey signature.
    /// For the client role (isServer=false, the only role this spike/the
    /// planned macOS app ever needs), the two implementations agree
    /// `sstp-chap.c` (GPL-2.0-or-later) is used ONLY as a read-only output oracle.
    ///
    /// W1-7a: takes the 16-byte `NTHash`, never a `String` password. The
    /// password→NTHash step is the single plaintext boundary
    /// (`MSCHAPv2.ntPasswordHash`); every value here is still a
    /// credential-equivalent derived secret and is wiped when locally owned.
    /// Returned keys belong to the caller and are not wiped here. Copies made
    /// by CryptoKit or other APIs are outside this function's control.
    public static func getMppeKeys(
        ntHash: NTHash, ntResponse: [UInt8], isServer: Bool
    ) -> (sendKey: [UInt8], recvKey: [UInt8]) {
        var passwordHashHash = MSCHAPv2.hashNtPasswordHash(ntHash)
        defer { zeroize(&passwordHashHash) }
        var masterKey = getMasterKey(passwordHashHash: passwordHashHash, ntResponse: ntResponse)
        defer { zeroize(&masterKey) }
        let sendKey = getAsymmetricStartKey(masterKey: masterKey, sessionKeyLength: 16, isSend: true, isServer: isServer)
        let recvKey = getAsymmetricStartKey(masterKey: masterKey, sessionKeyLength: 16, isSend: false, isServer: isServer)
        return (sendKey, recvKey)
    }

    /// Best-effort clearing for mutable local copies. Swift/CryptoKit may make
    /// additional copies; this helper deliberately does not claim to clear
    /// caller-owned inputs or returned values.
    private static func zeroize(_ data: inout Data) {
        data.resetBytes(in: data.startIndex..<data.endIndex)
    }

    private static func zeroize(_ bytes: inout [UInt8]) {
        for i in bytes.indices { bytes[i] = 0 }
    }
}
