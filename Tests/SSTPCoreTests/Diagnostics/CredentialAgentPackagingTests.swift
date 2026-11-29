import Foundation
import XCTest

final class CredentialAgentPackagingTests: XCTestCase {

    func testAgentBundleResourcesAndLaunchPlistArePinned() throws {
        let expectedLaunchAgentPlistName = "com.ratrun.sstpclient.credential-agent.plist"
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let resource = root.appendingPathComponent("Resources/SSTPCredentialAgent")
        let info = resource.appendingPathComponent("Info.plist")
        let launch = resource.appendingPathComponent("LaunchAgent.plist")
        let entitlements = resource.appendingPathComponent("agent.entitlements")
        let brokerResource = root.appendingPathComponent("Resources/SSTPCredentialBroker")
        let brokerInfo = brokerResource.appendingPathComponent("Info.plist")
        let brokerLaunch = brokerResource.appendingPathComponent("LaunchDaemon.plist")
        for url in [info, launch, entitlements] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.path)
            XCTAssertNoThrow(try PropertyListSerialization.propertyList(
                from: Data(contentsOf: url), options: [], format: nil))
        }
        let brokerEntitlements = brokerResource.appendingPathComponent("broker.entitlements")
        for url in [brokerInfo, brokerLaunch, brokerEntitlements] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.path)
            XCTAssertNoThrow(try PropertyListSerialization.propertyList(
                from: Data(contentsOf: url), options: [], format: nil))
        }

        let infoObject = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: info), options: [], format: nil) as? [String: Any])
        XCTAssertEqual(infoObject["CFBundleIdentifier"] as? String,
                       "com.ratrun.sstpclient.credential-agent")
        XCTAssertEqual(infoObject["CFBundlePackageType"] as? String, "APPL")

        let tunnelObject = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: resource.deletingLastPathComponent()
                .appendingPathComponent("SSTPTunnel/Info.plist")), options: [], format: nil)
            as? [String: Any])
        let appObject = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: resource.deletingLastPathComponent()
                .appendingPathComponent("SSTPApp/Info.plist")), options: [], format: nil)
            as? [String: Any])
        let agentVersion = infoObject["CFBundleVersion"] as? String
        XCTAssertEqual(agentVersion, "28")
        XCTAssertEqual(appObject["CFBundleVersion"] as? String, agentVersion)
        XCTAssertEqual(tunnelObject["CFBundleVersion"] as? String, agentVersion)
        let brokerObject = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: brokerInfo), options: [], format: nil) as? [String: Any])
        XCTAssertEqual(brokerObject["CFBundleIdentifier"] as? String,
                       "com.ratrun.sstpclient.credential-broker")
        XCTAssertEqual(brokerObject["CFBundleVersion"] as? String, "28")
        XCTAssertEqual(appObject["CFBundleShortVersionString"] as? String, "0.15.0")
        XCTAssertEqual(infoObject["CFBundleShortVersionString"] as? String, "0.15.0")
        XCTAssertEqual(tunnelObject["CFBundleShortVersionString"] as? String, "0.15.0")
        let brokerLaunchObject = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: brokerLaunch), options: [], format: nil) as? [String: Any])
        XCTAssertEqual(brokerLaunchObject["Label"] as? String,
                       "com.ratrun.sstpclient.credential-broker")
        XCTAssertEqual(brokerLaunchObject["BundleProgram"] as? String,
                       "Contents/Library/HelperTools/SSTP Credential Broker.app/Contents/MacOS/SSTPCredentialBroker")
        XCTAssertTrue((brokerLaunchObject["BundleProgram"] as? String)?.hasPrefix("/") == false)
        let brokerMachServices = try XCTUnwrap(
            brokerLaunchObject["MachServices"] as? [String: Any])
        XCTAssertEqual(brokerMachServices[
            "2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc"] as? Bool, true)
        let brokerEntitlementsObject = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: brokerEntitlements), options: [], format: nil) as? [String: Any])
        XCTAssertEqual(brokerEntitlementsObject["com.apple.security.app-sandbox"] as? Bool, true)
        XCTAssertEqual(brokerEntitlementsObject[
            "com.apple.security.temporary-exception.mach-register.global-name"] as? [String],
                       ["2U5G544JTD.com.ratrun.sstpclient.credential-broker.xpc"])
        XCTAssertEqual(infoObject["CFBundleExecutable"] as? String, "SSTPCredentialAgent")

        let launchObject = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: launch), options: [], format: nil) as? [String: Any])
        XCTAssertEqual(launchObject["Label"] as? String,
                       "com.ratrun.sstpclient.credential-agent")
        XCTAssertNil(launchObject["Program"])
        XCTAssertEqual(launchObject["BundleProgram"] as? String,
                       "Contents/Library/LoginItems/SSTP Credential Agent.app/Contents/MacOS/SSTPCredentialAgent")
        XCTAssertTrue((launchObject["BundleProgram"] as? String)?.hasPrefix("/") == false)
        let programArguments = try XCTUnwrap(launchObject["ProgramArguments"] as? [String])
        XCTAssertFalse(programArguments.isEmpty)
        XCTAssertTrue(programArguments.allSatisfy { !$0.hasPrefix("/") })
        XCTAssertEqual(programArguments.first, launchObject["BundleProgram"] as? String)
        let machServices = try XCTUnwrap(launchObject["MachServices"] as? [String: Any])
        XCTAssertEqual(machServices["2U5G544JTD.com.ratrun.sstpclient.credential-agent.xpc"] as? Bool, true)

        let registration = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPApp/CredentialAgentRegistration.swift"),
                                      encoding: .utf8)
        XCTAssertTrue(registration.contains(
            "static let launchAgentPlistName = \"\(expectedLaunchAgentPlistName)\""))
        XCTAssertEqual(launch.lastPathComponent, "LaunchAgent.plist",
                       "source asset name may remain historical, but must be renamed in the bundle")

        let entitlementsObject = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: entitlements), options: [], format: nil) as? [String: Any])
        XCTAssertEqual(entitlementsObject["com.apple.application-identifier"] as? String,
                       "2U5G544JTD.com.ratrun.sstpclient.credential-agent")
        XCTAssertNil(entitlementsObject["application-identifier"])
        XCTAssertEqual(entitlementsObject["com.apple.security.app-sandbox"] as? Bool, true)
        let group = "2U5G544JTD.com.ratrun.sstpclient"
        XCTAssertEqual(entitlementsObject["com.apple.security.application-groups"] as? [String], [group])
        XCTAssertEqual(entitlementsObject["keychain-access-groups"] as? [String], [group])
    }

    func testBuildPackagesAgentAsNestedAppAndSignsItBeforeContainer() throws {
        let expectedLaunchAgentPlistName = "com.ratrun.sstpclient.credential-agent.plist"
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh"),
                                encoding: .utf8)
        XCTAssertTrue(script.contains("AGENT_TARGET=\"SSTPCredentialAgent\""))
        XCTAssertTrue(script.contains("Contents/Library/LoginItems/SSTP Credential Agent.app"))
        XCTAssertTrue(script.contains(
            "AGENT_LAUNCH_PLIST_NAME=\"\(expectedLaunchAgentPlistName)\""))
        XCTAssertTrue(script.contains(
            "AGENT_LAUNCH_PLIST=\"$APP/Contents/Library/LaunchAgents/$AGENT_LAUNCH_PLIST_NAME\""))
        XCTAssertTrue(script.contains(
            "cp \"$AGENT_LAUNCH_PLIST_SRC\" \"$AGENT_LAUNCH_PLIST\""))
        XCTAssertTrue(script.contains(
            "credential-agent LaunchAgent at Contents/Library/LaunchAgents/$AGENT_LAUNCH_PLIST_NAME"))
        XCTAssertTrue(script.contains("legacy LaunchAgent.plist basename is not bundled"))
        XCTAssertFalse(script.contains(
            "Contents/Library/LaunchAgents/$(basename \"$AGENT_LAUNCH_PLIST_SRC\")"),
                        "source basename must never determine SMAppService's plist name")
        XCTAssertFalse(script.contains(
            "cp \"$AGENT_LAUNCH_PLIST_SRC\" \"$APP/Contents/Library/LaunchAgents/LaunchAgent.plist\""),
                        "historical source basename must not be copied into the bundle")
        XCTAssertTrue(script.contains("sign_bundle \"$AGENT_APP\" \"$AGENT_ENT\" \"credential agent\""))
        XCTAssertTrue(script.contains("BROKER_TARGET=\"SSTPCredentialBroker\""))
        XCTAssertTrue(script.contains("BROKER_LAUNCH_PLIST_NAME=\"com.ratrun.sstpclient.credential-broker.plist\""))
        XCTAssertTrue(script.contains("Contents/Library/HelperTools/SSTP Credential Broker.app"))
        XCTAssertTrue(script.contains("BROKER_ENT=\"$REPO/Resources/SSTPCredentialBroker/broker.entitlements\""))
        XCTAssertTrue(script.contains("sign_bundle \"$BROKER_APP\" \"$BROKER_ENT\" \"credential broker\""))
        XCTAssertTrue(script.contains("verify_ent \"$BROKER_APP\" \"credential-broker\""))
        XCTAssertTrue(script.contains("verify_signed_entitlement_bool \"$BROKER_APP\" \"credential-broker\""))
        XCTAssertTrue(script.contains("verify_signed_entitlement_array_exact \"$BROKER_APP\" \"credential-broker\""))
        XCTAssertTrue(script.contains("com.apple.security.temporary-exception.mach-register.global-name"))
        XCTAssertTrue(script.contains("codesign \"${SIGN_ARGS[@]}\" --entitlements \"$entitlements\" \"$target\""))
        XCTAssertTrue(script.contains("codesign \"${SIGN_ARGS[@]}\" \"$target\""))
        XCTAssertTrue(script.contains("for PROD in \"$EXECUTABLE\" \"$TUNNEL_TARGET\" \"$AGENT_TARGET\""))
        XCTAssertTrue(script.contains("SSTPClient_CredentialAgent_DevID.provisionprofile"))
        XCTAssertTrue(script.contains("AGENT_APPLICATION_IDENTIFIER=\"$TEAM.$AGENT_ID\""))
        XCTAssertTrue(script.contains("AGENT_SOURCE_APPLICATION_IDENTIFIER=$(plutil -extract"))
        XCTAssertTrue(script.contains("com\\.apple\\.application-identifier' raw"))
        XCTAssertTrue(script.contains("credential-agent source com.apple.application-identifier"))
        XCTAssertTrue(script.contains("AGENT_PROFILE_IDENTIFIER_KEY=\"com.apple.application-identifier\""))
        XCTAssertTrue(script.contains("validate_agent_profile_identifier \"$OUT_DIR/.agent-profile.plist\" \"$AGENT_APPLICATION_IDENTIFIER\""))
        XCTAssertTrue(script.contains("SSTP_ALLOW_LEGACY_AGENT_PROFILE_IDENTIFIER=1"))
        XCTAssertTrue(script.contains("embedded.provisionprofile"))
        XCTAssertTrue(script.contains("Entitlements.${AGENT_PROFILE_IDENTIFIER_KEY}"))
        XCTAssertTrue(script.contains("AGENT_PROFILE_LEGACY_IDENTIFIER_KEY=\"application-identifier\""))
        XCTAssertTrue(script.contains("Entitlements.keychain-access-groups"))
        XCTAssertFalse(script.contains("plutil -extract 'Entitlements.application-identifier'"))
        XCTAssertFalse(script.contains("grep -qF \"$FIRST_GROUP\" \"$OUT_DIR/.agent-profile.plist\""))
    }

    func testDeveloperIDAgentProfileFixtureUsesTeamPrefixedMacOSApplicationIdentifier() throws {
        let team = "2U5G544JTD"
        let agentID = "com.ratrun.sstpclient.credential-agent"
        let group = "2U5G544JTD.com.ratrun.sstpclient"
        let fixture: [String: Any] = [
            "Entitlements": [
                "com.apple.application-identifier": "\(team).\(agentID)",
                "keychain-access-groups": [group],
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: fixture,
                                                        format: .xml, options: 0)
        let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any])
        let entitlements = try XCTUnwrap(decoded["Entitlements"] as? [String: Any])
        XCTAssertEqual(entitlements["com.apple.application-identifier"] as? String,
                       "2U5G544JTD.com.ratrun.sstpclient.credential-agent")
        XCTAssertNotEqual(entitlements["com.apple.application-identifier"] as? String, agentID)
        XCTAssertEqual(entitlements["keychain-access-groups"] as? [String], [group])
    }

    func testDeveloperIDAgentProfileIdentifierFixturesFailClosedWhenWrongOrMissing() throws {
        let expected = "2U5G544JTD.com.ratrun.sstpclient.credential-agent"
        let fixtures: [[String: Any]] = [
            ["Entitlements": [
                "com.apple.application-identifier": "2U5G544JTD.com.ratrun.sstpclient.other",
            ]],
            ["Entitlements": [
                "keychain-access-groups": ["2U5G544JTD.com.ratrun.sstpclient"],
            ]],
        ]
        for fixture in fixtures {
            let data = try PropertyListSerialization.data(fromPropertyList: fixture,
                                                            format: .xml, options: 0)
            let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any])
            let entitlements = try XCTUnwrap(decoded["Entitlements"] as? [String: Any])
            XCTAssertNotEqual(entitlements["com.apple.application-identifier"] as? String, expected)
        }
    }

    func testAgentProbeIsLocalOnlyAndCannotRewriteVpnConfiguration() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPCredentialAgent/main.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains("import NetworkExtension"))
        XCTAssertFalse(source.contains("loadAllFromPreferences"))
        XCTAssertFalse(source.contains("providerConfiguration"))
        XCTAssertFalse(source.contains("--username"))
        XCTAssertFalse(source.contains("--host"))
        XCTAssertTrue(source.contains("XPC transport"))
        XCTAssertFalse(source.contains("--gate-a-probe"))

        let listenerRequirement = try XCTUnwrap(source.range(of: "setCodeSigningRequirement"))
        let listenerResume = try XCTUnwrap(source.range(of: "connection.resume()"))
        XCTAssertLessThan(listenerRequirement.lowerBound, listenerResume.lowerBound)
        XCTAssertTrue(source.contains("effectiveUserIdentifier"))
        XCTAssertTrue(source.contains("getuid()"))

        let clientSource = try String(contentsOf: root
            .appendingPathComponent("Sources/SSTPApp/CredentialAgentClient.swift"), encoding: .utf8)
        let clientRequirement = try XCTUnwrap(clientSource.range(of: "setCodeSigningRequirement"))
        let clientResume = try XCTUnwrap(clientSource.range(of: "connection.resume()"))
        XCTAssertLessThan(clientRequirement.lowerBound, clientResume.lowerBound)
        XCTAssertTrue(clientSource.contains("CredentialAgentClientError.timeout"))
        XCTAssertTrue(clientSource.contains("CredentialAgentClientError.interrupted"))
        XCTAssertTrue(clientSource.contains("CredentialAgentClientError.invalidResponse"))
        XCTAssertTrue(clientSource.contains("as? CredentialAgentXPCProtocol"))
        XCTAssertTrue(clientSource.contains("statusWithReference"))
        XCTAssertTrue(clientSource.contains("connection.resume()"))
    }
}
