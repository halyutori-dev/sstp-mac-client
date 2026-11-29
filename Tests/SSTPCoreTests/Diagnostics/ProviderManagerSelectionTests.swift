import XCTest
@testable import SSTPCore

final class ProviderManagerSelectionTests: XCTestCase {
    private let expected = "com.ratrun.sstpclient.tunnel"

    func testUnrelatedManagersDoNotGetSelectedAndCreateIsAllowed() {
        XCTAssertEqual(
            ProviderManagerSelection.choose(
                providerBundleIdentifiers: ["com.apple.other-vpn", nil], expected: expected),
            .create)
    }

    func testExactlyOneOwnedManagerIsSelected() {
        XCTAssertEqual(
            ProviderManagerSelection.choose(
                providerBundleIdentifiers: ["com.apple.other-vpn", expected, nil], expected: expected),
            .useExisting)
    }

    func testDuplicateOwnedManagersFailClosed() {
        XCTAssertEqual(
            ProviderManagerSelection.choose(
                providerBundleIdentifiers: [expected, expected], expected: expected),
            .ambiguous)
    }
}
