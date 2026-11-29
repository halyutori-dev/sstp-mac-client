import Foundation
import XCTest
@testable import SSTPKeychain

final class CredentialPayloadTests: XCTestCase {
    func testRoundTripPreservesUnicodeAndBinaryPassword() throws {
        let encoded = try CredentialPayload.encode(username: "合成-user", secret: [0, 255, 10, 42])
        let decoded = try CredentialPayload.decode(encoded)
        XCTAssertEqual(decoded.username, "合成-user")
        XCTAssertEqual(decoded.password, Data([0, 255, 10, 42]))
    }

    func testUnknownVersionAndMalformedPayloadAreRejectedWithoutEchoingData() {
        for value in ["not-json-synthetic-secret", "{\"version\":99,\"username\":\"synthetic\",\"password\":\"YQ==\"}"] {
            XCTAssertThrowsError(try CredentialPayload.decode(Data(value.utf8))) { error in
                XCTAssertFalse(String(describing: error).contains("synthetic"))
            }
        }
    }
}
