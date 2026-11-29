import Foundation
import XCTest
@testable import SSTPCore

final class PrivateCredentialProfileTests: XCTestCase {
    func testSecureProfileOmitsUsernameAndRestoresItsCredentialReference() throws {
        let credentialID = UUID()
        let profile = try ConnectionProfile.make(name: "test", host: "vpn.invalid", port: 443,
                                                  sni: "", username: "synthetic-private-username",
                                                  credentialID: credentialID)
        let encoded = try ProfileSet(profiles: [profile], selectedID: profile.id).encoded()
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("synthetic-private-username"))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("\"username\""))
        let decoded = try ProfileSet.decode(encoded)
        XCTAssertEqual(decoded.selected?.credentialID, credentialID)
        XCTAssertEqual(decoded.selected?.username, "")
        XCTAssertEqual(decoded.selected?.host, "vpn.invalid")
    }

    func testLegacyProfileStillLoadsUntilExplicitMigration() throws {
        let profile = try ConnectionProfile.make(name: "legacy", host: "vpn.invalid", port: 443,
                                                  sni: "", username: "synthetic-legacy")
        let restored = try ProfileSet.decode(ProfileSet(profiles: [profile]).encoded())
        XCTAssertEqual(restored.profiles.first?.username, "synthetic-legacy")
        XCTAssertNil(restored.profiles.first?.credentialID)
    }
}
