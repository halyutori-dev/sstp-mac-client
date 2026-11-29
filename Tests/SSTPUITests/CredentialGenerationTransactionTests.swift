import XCTest
@testable import SSTPApp

final class CredentialGenerationTransactionTests: XCTestCase {
    enum Failure: Error { case injected }

    func testSuccessfulOrder() {
        var calls: [String] = []
        let result = CredentialGenerationTransaction.run(
            prepare: { calls.append("prepare") }, discardNew: { calls.append("discard") },
            publish: { calls.append("publish") }, retireOld: { calls.append("retire") })
        XCTAssertEqual(result, .committed)
        XCTAssertEqual(calls, ["prepare", "publish", "retire"])
    }

    func testUncertainPublicationPreservesBothGenerations() {
        let result = CredentialGenerationTransaction.run(
            prepare: {}, discardNew: { XCTFail("new may already be live") },
            publish: { throw Failure.injected }, retireOld: { XCTFail("old may still be live") })
        XCTAssertEqual(result, .publicationUncertain)
    }

    func testPreparationFailureDiscardsOnlyNewItemAndReportsCleanupFailure() {
        for cleanupFails in [true, false] {
            var discarded = false
            let result = CredentialGenerationTransaction.run(
                prepare: { throw Failure.injected },
                discardNew: { discarded = true; if cleanupFails { throw Failure.injected } },
                publish: { XCTFail("must not publish") }, retireOld: { XCTFail("must retain old") })
            XCTAssertTrue(discarded)
            XCTAssertEqual(result, .preparationFailed(cleanupFailed: cleanupFails))
        }
    }

    func testRetirementFailureDoesNotRollbackPublication() {
        var published = false
        let result = CredentialGenerationTransaction.run(
            prepare: {}, discardNew: { XCTFail("new is live") },
            publish: { published = true }, retireOld: { throw Failure.injected })
        XCTAssertTrue(published)
        XCTAssertEqual(result, .retirementFailed)
    }
}
