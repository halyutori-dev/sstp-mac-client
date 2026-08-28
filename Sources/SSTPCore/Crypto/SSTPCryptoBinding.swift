// SSTPCryptoBinding.swift
//
// MS-SSTP Crypto Binding: HLAK formation, Compound MAC Key (CMK)
// derivation, and the Compound MAC (CMAC) itself.
//
// Sourced from two primary references that were cross-checked against
// each other (see the top-level report for the byte-level reconciliation):
//
//  1. The official [MS-SSTP] specification pages (learn.microsoft.com/
//     en-us/openspecs/windows_protocols/ms-sstp/...):
//       - "Key Used in the Crypto Binding HMAC-SHA1-160 Operation"
//         (HLAK formation, CMK Seed, the PRF+ / IKEv2-style KDF formula)
//       - "Input Data Used in the Crypto Binding HMAC-SHA256-256 Operation"
//         (CMAC covers the entire 112-byte Call Connected message with
//         the Compound MAC + Padding fields zeroed)
//       - "Crypto Binding Attribute" (exact byte layout: Reserved/
//         AttributeID/LengthPacket header, Reserved1/HashProtocol,
//         Nonce(32), CertHash+Padding(32 total), CompoundMAC+Padding1
//         (32 total))
//
//  2. sstp-client 1.0.20's sstp-cmac.c / sstp-state.c (GPL-2.0-or-later,
//     NOT reproduced or linked into this package -- read only, and used
//     as an implementation-parity oracle by compiling *that* file
//     unmodified and comparing outputs; see CMACParityTests.swift and
//     the top-level report).
//
// The two agree exactly: HLAK(client) = MasterSendKey || MasterReceiveKey,
// CMK = HMAC(HLAK, "SSTP inner method derived CMK" || LE16(len) || 0x01)
// (a single PRF+ iteration, since HMAC-SHA1/SHA256's native output length
// already equals the target CMK length of 20/32 bytes), and CMAC =
// HMAC(CMK, entire 112-byte Call Connected message with the Compound MAC
// field zeroed).

import Foundation
import CryptoKit

public enum SSTPCryptoBinding {

    public enum HashProtocol {
        case sha1
        case sha256

        /// Wire value of the Hash Protocol byte (MS-SSTP Crypto Binding
        /// Attribute): CERT_HASH_PROTOCOL_SHA1 = 0x01, _SHA256 = 0x02.
        public var wireByte: UInt8 {
            switch self {
            case .sha1: return 0x01
            case .sha256: return 0x02
            }
        }

        /// Native digest/MAC length: 20 bytes for SHA1, 32 for SHA256.
        /// This is also the CMK length and the un-padded Cert Hash /
        /// Compound MAC length; each of those two fields is always
        /// zero-padded out to 32 bytes on the wire (see
        /// buildCallConnectedMessage).
        public var length: Int {
            switch self {
            case .sha1: return 20
            case .sha256: return 32
            }
        }
    }

    // MARK: - HLAK (Higher-Layer Authentication Key)

    /// HLAK, 32 bytes. Per [MS-SSTP] "Key Used in the Crypto Binding..."
    /// section, for MS-CHAPv2-derived MPPE keys:
    ///   SSTP Client HLAK = MasterSendKey | MasterReceiveKey
    ///   SSTP Server HLAK = MasterReceiveKey | MasterSendKey
    /// `sendKey`/`recvKey` here are always from the LOCAL party's own
    /// point of view (i.e. pass MPPE.getMppeKeys(...).sendKey/.recvKey
    /// directly, regardless of isClient/isServer -- the swap is applied
    /// here, not by the caller).
    public static func hlak(sendKey: [UInt8], recvKey: [UInt8], isServer: Bool) -> [UInt8] {
        precondition(sendKey.count == 16 && recvKey.count == 16)
        return isServer ? (recvKey + sendKey) : (sendKey + recvKey)
    }

    // MARK: - CMK (Compound MAC Key)

    private static let cmkSeed: [UInt8] = Array("SSTP inner method derived CMK".utf8) // 29 bytes, ASCII

    /// CMK = HMAC(HLAK, Seed || LEN(u16, little-endian) || 0x01).
    /// This is T1 of the IKEv2-style PRF+(K,S,LEN) construction; since the
    /// desired CMK length (20 for SHA1, 32 for SHA256) equals the native
    /// output length of the underlying HMAC, T1 alone already provides
    /// the full output and no T2/T3/... chaining is needed.
    public static func compoundMacKey(hlak: [UInt8], hashProtocol: HashProtocol) -> [UInt8] {
        precondition(hlak.count == 32)
        precondition(cmkSeed.count == 29)
        let len = UInt16(hashProtocol.length)
        var message = Data(cmkSeed)
        message.append(UInt8(len & 0xff))        // LEN, little-endian, low byte
        message.append(UInt8((len >> 8) & 0xff)) //                     high byte
        message.append(0x01)                     // iteration counter
        let key = SymmetricKey(data: hlak)
        switch hashProtocol {
        case .sha1:
            return Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256:
            return Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
        }
    }

    // MARK: - CMAC (Compound MAC)

    /// CMAC = HMAC(CMK, message), where `message` is the entire 112-byte
    /// Call Connected packet with the Compound MAC (and Padding1) field
    /// zeroed. Returns 20 bytes (SHA1) or 32 bytes (SHA256).
    public static func compoundMac(cmk: [UInt8], message: [UInt8], hashProtocol: HashProtocol) -> [UInt8] {
        precondition(cmk.count == hashProtocol.length)
        let key = SymmetricKey(data: cmk)
        switch hashProtocol {
        case .sha1:
            return Array(HMAC<Insecure.SHA1>.authenticationCode(for: Data(message), using: key))
        case .sha256:
            return Array(HMAC<SHA256>.authenticationCode(for: Data(message), using: key))
        }
    }

    /// Convenience: CMK+CMAC in one call, from the raw MPPE send/recv
    /// keys, matching the wiring in sstp-state.c's sstp_state_send_connect().
    public static func computeCompoundMac(
        mppeSendKey: [UInt8], mppeRecvKey: [UInt8], isServer: Bool,
        callConnectedMessageWithZeroedMac message: [UInt8], hashProtocol: HashProtocol
    ) -> [UInt8] {
        let key = hlak(sendKey: mppeSendKey, recvKey: mppeRecvKey, isServer: isServer)
        let cmk = compoundMacKey(hlak: key, hashProtocol: hashProtocol)
        return compoundMac(cmk: cmk, message: message, hashProtocol: hashProtocol)
    }

    // MARK: - Call Connected message (SSTP_MSG_CALL_CONNECTED, 112 bytes)

    /// Builds the 112-byte SSTP_MSG_CALL_CONNECTED packet containing one
    /// Crypto Binding attribute, per [MS-SSTP] "Crypto Binding Attribute":
    ///
    ///   [0:4)   SSTP header:  version=0x10, flags=0x01(ctrl), length=0x0070 (BE u16)
    ///   [4:8)   Ctrl header:  type=0x0004 (CALL_CONNECTED, BE u16), nattr=0x0001 (BE u16)
    ///   [8:12)  Attr header:  reserved=0x00, attrID=0x03(CRYPTO_BIND), lengthPacket=0x0068=104 (BE u16)
    ///   [12:15) Reserved1 (3 bytes, zero)
    ///   [15:16) Hash Protocol (1 byte)
    ///   [16:48) Nonce (32 bytes)
    ///   [48:80) Cert Hash (32 bytes: real hash left-justified, zero-padded to 32)
    ///   [80:112) Compound MAC (32 bytes: real MAC left-justified, zero-padded to 32,
    ///            passed in as `compoundMac` -- pass nil, or all-zero, when the
    ///            caller is about to compute the MAC over this very buffer)
    ///
    /// `certHash` must be exactly hashProtocol.length bytes (20 for SHA1,
    /// 32 for SHA256); it is placed at [48:48+len) and the remainder up to
    /// byte 80 is zero-padding, matching the spec's Padding field.
    /// Likewise for `compoundMac` at [80:80+len).
    public static func buildCallConnectedMessage(
        nonce: [UInt8], certHash: [UInt8], hashProtocol: HashProtocol, compoundMac: [UInt8]?
    ) -> [UInt8] {
        precondition(nonce.count == 32)
        precondition(certHash.count == hashProtocol.length)
        if let mac = compoundMac { precondition(mac.count == hashProtocol.length) }

        var msg = [UInt8](repeating: 0, count: 112)
        msg[0] = 0x10 // SSTP_PROTO_VER
        msg[1] = 0x01 // SSTP_MSG_FLAG_CTRL
        msg[2] = 0x00 // length = 112, big-endian
        msg[3] = 0x70
        msg[4] = 0x00 // ctrl type = SSTP_MSG_CONNECTED (0x0004), big-endian
        msg[5] = 0x04
        msg[6] = 0x00 // nattr = 1, big-endian
        msg[7] = 0x01
        msg[8] = 0x00  // attribute reserved
        msg[9] = 0x03  // SSTP_ATTR_CRYPTO_BIND
        msg[10] = 0x00 // attribute LengthPacket = 104, big-endian
        msg[11] = 0x68
        // msg[12..15) Reserved1 already zero.
        msg[15] = hashProtocol.wireByte
        for (i, b) in nonce.enumerated() { msg[16 + i] = b }
        for (i, b) in certHash.enumerated() { msg[48 + i] = b }
        if let mac = compoundMac {
            for (i, b) in mac.enumerated() { msg[80 + i] = b }
        }
        return msg
    }
}
