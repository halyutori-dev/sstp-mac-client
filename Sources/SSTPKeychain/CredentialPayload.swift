import Foundation
import Security

/// Serialized only into kSecValueData, never into searchable attributes or files.
/// The format version is deliberately separate from the non-secret item marker.
struct CredentialPayload: Codable {
    let version: Int
    let username: String
    let password: Data

    static let marker = Data("sstp-credential-v2".utf8)

    static func encode(username: String, secret: [UInt8]) throws -> Data {
        guard !username.isEmpty, !secret.isEmpty else { throw KeychainCredentialError.empty }
        return try JSONEncoder().encode(Self(version: 2, username: username, password: Data(secret)))
    }

    static func decode(_ data: Data) throws -> Self {
        // Never propagate DecodingError: its diagnostic can contain input data.
        guard let payload = try? JSONDecoder().decode(Self.self, from: data),
              payload.version == 2, !payload.username.isEmpty, !payload.password.isEmpty else {
            throw KeychainCredentialError.status(errSecDecode, operation: "credentialPayload")
        }
        return payload
    }
}
