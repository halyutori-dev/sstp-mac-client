import XCTest
@testable import SSTPApp

final class CredentialAgentGateAUITests: XCTestCase {
    func testGateARequiresEnabledRegistrationAndAvailableXPC() {
        XCTAssertEqual(
            CredentialAgentGateAUIState.resolve(
                registration: .notRegistered, availability: .available),
            .registrationRequired)
        XCTAssertEqual(
            CredentialAgentGateAUIState.resolve(
                registration: .requiresApproval, availability: .available),
            .approvalRequired)
        XCTAssertEqual(
            CredentialAgentGateAUIState.resolve(
                registration: .enabled, availability: .notConnected),
            .xpcUnavailable)
        XCTAssertTrue(
            CredentialAgentGateAUIState.resolve(
                registration: .enabled, availability: .available).canOperate)
    }

    func testProfileEditorGateAUsesExplicitOperationAndRedactedMessages() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPApp/ProfileEditorSheet.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("SecureField(\"パスワード\""))
        XCTAssertTrue(source.contains("credentialAgentClient.save"))
        XCTAssertTrue(source.contains("credentialAgentClient.delete"))
        XCTAssertTrue(source.contains("credentialStatus != .available"))
        XCTAssertTrue(source.contains("tunnel.startGateAProbe"))
        XCTAssertTrue(source.contains("tunnel.startGateBProbe"))
        XCTAssertTrue(source.contains("Gate B構成で起動して測定"))
        XCTAssertTrue(source.contains("credentialSecret = \"\""))
        XCTAssertFalse(source.contains("secret.len"))
        XCTAssertFalse(source.contains("persistentReference.bytes"))
    }

    func testReopeningSheetRestoresReferencePrivatelyFromAgentStatus() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPApp/ProfileEditorSheet.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("pending ?? draft.flatMap"))
        XCTAssertTrue(source.contains("statusWithReference"))
        XCTAssertTrue(source.contains("credentialReference = status == .available ? reference : nil"))
        XCTAssertTrue(source.contains("credentialReference = nil"))
    }
}
