import Foundation
import Security
import XCTest
@testable import SSTPCore
@testable import SSTPCredentialAgentSupport
@testable import SSTPCredentialBrokerSupport

final class CredentialAgentGateATests: XCTestCase {

    func testGateAIsExplicitAndNotAProductionStrategy() {
        let configuration: [String: Any] = [
            CredentialStrategy.configurationKey: CredentialAgentGateA.strategyValue,
            "credentialAgentVersion": CredentialAgentGateA.configurationVersion,
            "gateAProbe": true,
        ]
        XCTAssertTrue(CredentialAgentGateA.isExplicit(configuration: configuration))
        XCTAssertFalse(CredentialStrategy.availableCases.contains { $0.rawValue == CredentialAgentGateA.strategyValue })
        XCTAssertEqual(CredentialStrategy.from(configuration: configuration), .rootFile)
    }

    func testGateARequiresAllExplicitMarkers() {
        let base: [String: Any] = [
            CredentialStrategy.configurationKey: CredentialAgentGateA.strategyValue,
            "credentialAgentVersion": CredentialAgentGateA.configurationVersion,
            "gateAProbe": true,
        ]
        XCTAssertTrue(CredentialAgentGateA.isExplicit(configuration: base))
        XCTAssertFalse(CredentialAgentGateA.isExplicit(configuration: [
            CredentialStrategy.configurationKey: CredentialAgentGateA.strategyValue,
            "credentialAgentVersion": CredentialAgentGateA.configurationVersion,
        ]))
        XCTAssertFalse(CredentialAgentGateA.isExplicit(configuration: [
            CredentialStrategy.configurationKey: CredentialAgentGateA.strategyValue,
            "credentialAgentVersion": "wrong",
            "gateAProbe": true,
        ]))
    }

    func testItemSpecificationUsesDPKeychainAndStableProfileAccount() throws {
        let id = UUID(uuidString: "A3E05308-2D7A-4A67-AE4A-5474551D5BE0")!
        let query = try XCTUnwrap(CredentialAgentKeychain.itemQuery(profileID: id))
        XCTAssertEqual(query[kSecAttrService as String] as? String,
                       CredentialAgentKeychain.service)
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, id.uuidString)
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String,
                       AppGroup.identifier)
        XCTAssertEqual(CredentialAgentKeychain.dedicatedAccessGroup, AppGroup.identifier)
    }

    func testPersistentReferenceLookupUsesOnlyReferenceAndDPSelector() throws {
        let reference = Data([0x01, 0x02, 0x03])
        let query = try XCTUnwrap(
            CredentialAgentKeychain.persistentReferenceLookupQuery(reference: reference))
        XCTAssertEqual(query[kSecValuePersistentRef as String] as? Data, reference)
        XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        // A persistent reference is already the item selector. Combining it
        // with profile-attribute filters is the restart-only errSecParam bug.
        XCTAssertNil(query[kSecClass as String])
        XCTAssertNil(query[kSecAttrAccessGroup as String])
        XCTAssertNil(query[kSecAttrSynchronizable as String])
        XCTAssertNil(query[kSecMatchItemList as String])
        XCTAssertNil(CredentialAgentKeychain.persistentReferenceLookupQuery(reference: Data()))
    }

    func testStatusReacquiresPersistentReferenceAfterRestart() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPCredentialAgent/main.swift"), encoding: .utf8)
        let statusStart = try XCTUnwrap(source.range(of: "func status("))
        let saveStart = try XCTUnwrap(source.range(of: "func save("))
        let statusSource = String(source[statusStart.lowerBound..<saveStart.lowerBound])
        XCTAssertTrue(statusSource.contains("persistentReference(profileID: id)"))
        XCTAssertFalse(statusSource.contains("CredentialAgentKeychain.save"))
        XCTAssertTrue(statusSource.contains("probe(reference: reference)"))
    }

    func testProbeSuccessClassificationIsRetainedBeforeCleanup() {
        XCTAssertEqual(
            CredentialAgentKeychain.probeOutcome(status: errSecSuccess, returnedData: true),
            .available)
        XCTAssertEqual(
            CredentialAgentKeychain.probeOutcome(status: errSecSuccess, returnedData: false),
            .internalFailure)
    }

    func testUnavailableSecurityServiceHasSafeGateAClassification() {
        XCTAssertEqual(
            CredentialAgentKeychain.probeOutcome(status: errSecNotAvailable,
                                                 returnedData: false),
            .securityServiceUnavailable)
        XCTAssertEqual(
            CredentialAgentXPCResult(rawValue: "securityServiceUnavailable"),
            .securityServiceUnavailable)
    }

    func testGateBEnvelopeBindsEveryNonSecretFieldAndExpires() {
        let profile = UUID()
        let session = UUID()
        let nonce = try! CredentialBrokerXPC.makeNonce()
        let expiry = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(nonce.count, CredentialBrokerXPC.nonceLength)
        XCTAssertEqual(
            CredentialBrokerXPC.validatePing(
                apiVersion: CredentialBrokerXPC.apiVersion,
                profileID: profile.uuidString, requestingUID: 501, generation: 7,
                sessionID: session.uuidString, nonce: nonce, expiresAt: expiry,
                now: Date(timeIntervalSince1970: 9_999)), .valid)
        XCTAssertFalse(CredentialBrokerXPC.matches(
            apiVersion: CredentialBrokerXPC.apiVersion,
            profileID: profile.uuidString, requestingUID: 502, generation: 7,
            sessionID: session.uuidString, nonce: nonce, expiresAt: expiry,
            expectedProfileID: profile.uuidString, expectedUID: 501,
            expectedGeneration: 7, expectedSessionID: session.uuidString,
            expectedNonce: nonce, expectedExpiry: expiry))
        XCTAssertEqual(
            CredentialBrokerXPC.validatePing(
                apiVersion: CredentialBrokerXPC.apiVersion,
                profileID: profile.uuidString, requestingUID: 501, generation: 7,
                sessionID: session.uuidString, nonce: nonce,
                expiresAt: Date(timeIntervalSince1970: 20_031),
                now: Date(timeIntervalSince1970: 20_000)), .expired)

        XCTAssertTrue(CredentialBrokerXPC.matchesFresh(
            apiVersion: CredentialBrokerXPC.apiVersion,
            profileID: profile.uuidString, requestingUID: 501, generation: 7,
            sessionID: session.uuidString, nonce: nonce, expiresAt: expiry,
            expectedProfileID: profile.uuidString, expectedUID: 501,
            expectedGeneration: 7, expectedSessionID: session.uuidString,
            expectedNonce: nonce, expectedExpiry: expiry,
            now: Date(timeIntervalSince1970: 9_999)))
        XCTAssertFalse(CredentialBrokerXPC.matchesFresh(
            apiVersion: CredentialBrokerXPC.apiVersion,
            profileID: profile.uuidString, requestingUID: 501, generation: 7,
            sessionID: session.uuidString, nonce: nonce, expiresAt: expiry,
            expectedProfileID: profile.uuidString, expectedUID: 501,
            expectedGeneration: 7, expectedSessionID: session.uuidString,
            expectedNonce: nonce, expectedExpiry: expiry,
            now: Date(timeIntervalSince1970: 10_001)))
    }

    func testGateBReplayCacheRejectsReplayAndLiveCapacityOverflow() {
        var cache = CredentialBrokerReplayCache(capacity: 2)
        let now = Date(timeIntervalSince1970: 100)
        let a = Data(repeating: 1, count: 32)
        let b = Data(repeating: 2, count: 32)
        let c = Data(repeating: 3, count: 32)
        XCTAssertTrue(cache.accept(a, expiresAt: now.addingTimeInterval(30), now: now))
        XCTAssertFalse(cache.accept(a, expiresAt: now.addingTimeInterval(30), now: now))
        XCTAssertTrue(cache.accept(b, expiresAt: now.addingTimeInterval(30), now: now))
        XCTAssertFalse(cache.accept(c, expiresAt: now.addingTimeInterval(30), now: now))
    }

    func testGateBRegistrationStateIgnoresStaleCallbacksAndSuppressesTimeout() {
        var state = CredentialBrokerRegistrationState()
        let first = state.beginConnection()
        state.fail(token: first)
        XCTAssertTrue(state.consumeRetry(token: first))
        let current = state.beginConnection()
        state.success(token: current)
        state.timeout(token: current)
        XCTAssertFalse(state.consumeRetry(token: current))
        state.disconnected(token: current)
        XCTAssertTrue(state.consumeRetry(token: current))
        state.success(token: current)
        state.fail(token: first)
        XCTAssertFalse(state.consumeRetry(token: current))
    }

    func testGateBIsExplicitAndDoesNotBecomeProductionStrategy() {
        let configuration = CredentialBrokerGateB.providerConfiguration(
            profileID: UUID(), host: "vpn.example.com", port: 443, sni: "",
            routes: "vpn-subnet", userUID: 501)
        XCTAssertTrue(CredentialBrokerGateB.isExplicit(configuration: configuration))
        XCTAssertFalse(CredentialStrategy.availableCases.contains {
            $0.rawValue == CredentialBrokerGateB.strategyValue
        })
    }

    func testGateBContractHasNoCredentialOrNetworkExtensionSurface() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPCredentialBrokerSupport/CredentialBrokerXPC.swift"),
                                encoding: .utf8)
        XCTAssertFalse(source.contains("import Security"))
        XCTAssertFalse(source.contains("CredentialAgentKeychain"))
        XCTAssertFalse(source.contains("password"))
        XCTAssertFalse(source.contains("username"))
        XCTAssertTrue(source.contains("nonceLength"))
        XCTAssertTrue(source.contains("maximumLifetime"))
    }

    func testKeychainSurfaceHasNoSecretReadAPIOrRawStatusDescription() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPCredentialAgentSupport/CredentialAgentKeychain.swift"),
                                 encoding: .utf8)
        XCTAssertFalse(source.contains("readSecret"))
        XCTAssertFalse(source.contains("OSStatus("))
        XCTAssertTrue(source.contains("SecItemUpdate"))
        XCTAssertTrue(source.contains("kSecUseDataProtectionKeychain"))
        XCTAssertTrue(source.contains("kSecAttrAccessibleWhenUnlockedThisDeviceOnly"))
    }

    func testGateAProviderReportsOnlySafeReferenceClassification() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPTunnel/PacketTunnelProvider.swift"),
                                 encoding: .utf8)
        XCTAssertTrue(source.contains("CredentialAgentKeychain.probe"))
        XCTAssertTrue(source.contains("classification=\\(probe.rawValue"))
        XCTAssertFalse(source.contains("user.len="))
        XCTAssertFalse(source.contains("secret.len="))
        XCTAssertFalse(source.contains("reference.bytes"))
    }

    func testXPCIdentityAndVersionArePinned() {
        XCTAssertEqual(CredentialAgentXPC.apiVersion, "credential-agent.xpc.v1")
        XCTAssertEqual(CredentialAgentXPC.machServiceName,
                       "2U5G544JTD.com.ratrun.sstpclient.credential-agent.xpc")
        XCTAssertEqual(CredentialAgentXPC.appRequirement,
                       "anchor apple generic and identifier \"com.ratrun.sstpclient\" and certificate leaf[subject.OU] = \"2U5G544JTD\"")
        XCTAssertEqual(CredentialAgentXPC.agentRequirement,
                       "anchor apple generic and identifier \"com.ratrun.sstpclient.credential-agent\" and certificate leaf[subject.OU] = \"2U5G544JTD\"")
    }

    func testPeerUIDCheckIsFailClosed() {
        XCTAssertTrue(CredentialAgentXPCSecurity.acceptsPeer(uid: 501, effectiveUID: 501))
        XCTAssertFalse(CredentialAgentXPCSecurity.acceptsPeer(uid: 502, effectiveUID: 501))
    }

    func testXPCResponsesContainOnlySafeClassifications() {
        XCTAssertEqual(CredentialAgentXPCResult(rawValue: "available"), .available)
        XCTAssertEqual(CredentialAgentXPCResult(rawValue: "unsupportedConfiguration"), .unsupportedConfiguration)
        XCTAssertNil(CredentialAgentXPCResult(rawValue: "OSStatus(-25300)"))
    }

    func testXPCRequestValidationRejectsInvalidVersionUUIDAndSecret() {
        let valid = "A3E05308-2D7A-4A67-AE4A-5474551D5BE0"
        XCTAssertNotNil(CredentialAgentXPC.profileID(valid, apiVersion: CredentialAgentXPC.apiVersion))
        XCTAssertNil(CredentialAgentXPC.profileID(valid, apiVersion: "credential-agent.xpc.v0"))
        XCTAssertNil(CredentialAgentXPC.profileID("not-a-uuid", apiVersion: CredentialAgentXPC.apiVersion))
        XCTAssertTrue(CredentialAgentXPC.acceptsSecret(Data([1])))
        XCTAssertFalse(CredentialAgentXPC.acceptsSecret(Data()))
        XCTAssertFalse(CredentialAgentXPC.acceptsSecret(
            Data(repeating: 1, count: CredentialAgentXPC.maxSecret + 1)))
        XCTAssertEqual(CredentialAgentXPC.maxSecret, ProviderMessage.maxSecret)
        XCTAssertEqual(CredentialAgentXPC.validate(
            profileID: valid, apiVersion: "credential-agent.xpc.v0"), .unsupportedVersion)
        XCTAssertEqual(CredentialAgentXPC.validate(
            profileID: "not-a-uuid", apiVersion: CredentialAgentXPC.apiVersion), .invalidProfile)
    }

    func testGateAProviderConfigurationContainsOnlyPublicMetadata() {
        let id = UUID(uuidString: "A3E05308-2D7A-4A67-AE4A-5474551D5BE0")!
        let configuration = CredentialAgentGateA.providerConfiguration(
            profileID: id, host: "vpn.example.com", port: 443,
            sni: "", routes: "vpn-subnet")
        XCTAssertTrue(CredentialAgentGateA.isExplicit(configuration: configuration))
        XCTAssertEqual(configuration[CredentialAgentGateA.profileIDKey] as? String,
                       id.uuidString)
        XCTAssertNil(configuration["password"])
        XCTAssertNil(configuration["secret"])
        XCTAssertNil(configuration["passwordReference"])
        XCTAssertNil(configuration["persistentReference"])
    }

    func testNormalProductionStrategyRemainsRootFileOnly() throws {
        XCTAssertEqual(CredentialStrategy.availableCases, [.rootFile])
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let tunnel = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPApp/TunnelController.swift"), encoding: .utf8)
        XCTAssertTrue(tunnel.contains("proto.passwordReference = nil"))
        XCTAssertTrue(tunnel.contains("CredentialStrategy.availableCases.contains(selectedStrategy)"))
        XCTAssertTrue(tunnel.contains("startGateAProbe"))
    }
}
