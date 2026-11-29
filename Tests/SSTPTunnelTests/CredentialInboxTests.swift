import XCTest
import SSTPCore
@testable import SSTPTunnelKit

final class CredentialInboxTests: XCTestCase {

    func testStartMarkerOptionsAcceptsDataAndNSDataWithUnrelatedOptions() throws {
        let sender = EphemeralCredentialSender()
        let marker = sender.startMarker()

        let dataOptions: [String: NSObject] = [
            EphemeralCredentialSender.startMarkerKey: marker as NSObject,
            "com.apple.networkextension.added": NSString(string: "ignored"),
        ]
        let extractedData = try StartMarkerOptions.marker(from: dataOptions)
        XCTAssertEqual(extractedData, marker)
        XCTAssertNoThrow(try EphemeralCredentialReceiver(marker: extractedData))

        // Foundation may bridge the same option back as NSData.  Keep this
        // separate from the unrelated-option case so both accepted bridges
        // remain explicit in the test contract.
        let nsDataOptions: [String: NSObject] = [
            EphemeralCredentialSender.startMarkerKey: NSData(data: marker),
        ]
        let extractedNSData = try StartMarkerOptions.marker(from: nsDataOptions)
        XCTAssertEqual(extractedNSData, marker)
        XCTAssertNoThrow(try EphemeralCredentialReceiver(marker: extractedNSData))
    }

    func testStartMarkerOptionsMissingOrMalformedFailsClosed() throws {
        XCTAssertThrowsError(try StartMarkerOptions.marker(from: nil)) { error in
            XCTAssertEqual(error as? StartMarkerOptionsError, .missing)
        }
        XCTAssertThrowsError(try StartMarkerOptions.marker(from: [:])) { error in
            XCTAssertEqual(error as? StartMarkerOptionsError, .missing)
        }

        let wrongType: [String: NSObject] = [
            EphemeralCredentialSender.startMarkerKey: NSString(string: "not-a-marker"),
        ]
        XCTAssertThrowsError(try StartMarkerOptions.marker(from: wrongType)) { error in
            XCTAssertEqual(error as? StartMarkerOptionsError, .malformed)
        }
    }

    func testStartMarkerReceiverRejectsBadLengthVersionAndKind() throws {
        let sender = EphemeralCredentialSender()
        let valid = sender.startMarker()

        XCTAssertThrowsError(try EphemeralCredentialReceiver(marker: Data(valid.dropLast())))

        var wrongVersion = valid
        wrongVersion[0] = EphemeralCredentialSender.version &+ 1
        XCTAssertThrowsError(try EphemeralCredentialReceiver(marker: wrongVersion))

        var wrongKind = valid
        wrongKind[1] = EphemeralCredentialSender.markerKind &+ 1
        XCTAssertThrowsError(try EphemeralCredentialReceiver(marker: wrongKind))
    }

    /// WP3b: 値渡しの初期化子（削除済み）は Array の copy-on-write により、呼び出し側の
    /// 配列をあとでゼロ消去しても「複製」を消すだけで本物の秘密は `InMemoryCredential`
    /// 側に残ったままになった。所有権を移す `consuming` init（現在の唯一の初期化子）は
    /// 呼び出し側の配列をその場で空へ差し替えるので、複製は起きず、消去責任は deinit へ
    /// 一本化される。
    func testConsumingInitTransfersOwnershipAndClearsCallerBuffer() throws {
        var secret: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD]
        let original = secret

        let credential = InMemoryCredential(username: "consumed-user", consuming: &secret)

        XCTAssertEqual(secret, [], "所有権移転後、呼び出し側の配列は空になっているべき")
        XCTAssertEqual(credential.username, "consumed-user")

        let observed: [UInt8] = try credential.withSecret { secretBytes in
            secretBytes.withBytes { raw in Array(raw) }
        }
        XCTAssertEqual(observed, original, "credential 側は元のバイト列を保持しているべき")
    }
}
