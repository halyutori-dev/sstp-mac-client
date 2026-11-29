// Development-only executable; never a SwiftPM product or part of the shipped app.
// Uses the actual SSTPKeychain library. Only random synthetic items are created.
import Darwin
import Foundation
import LocalAuthentication
@preconcurrency import Security
import SSTPKeychain

enum AuditError: Error { case failure(String) }
let ownGroup = "2U5G544JTD.com.ratrun.sstpclient.tunnel"

func require(_ condition: Bool, _ label: String) throws {
    if !condition { throw AuditError.failure(label) }
}

func copyByReference(_ ref: Data, attributes: Bool) -> (OSStatus, CFTypeRef?) {
    var result: CFTypeRef?
    let context = LAContext()
    context.interactionNotAllowed = true
    let query: [String: Any] = [
        kSecUseDataProtectionKeychain as String: true,
        kSecValuePersistentRef as String: ref,
        (attributes ? kSecReturnAttributes : kSecReturnData) as String: true,
        kSecUseAuthenticationContext as String: context,
    ]
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    return (status, result)
}

func containsSentinel(_ value: Any, patterns: [Data]) -> Bool {
    if let data = value as? Data { return patterns.contains { data.range(of: $0) != nil } }
    if let string = value as? String { return containsSentinel(Data(string.utf8), patterns: patterns) }
    if let dictionary = value as? [String: Any] {
        return dictionary.contains { containsSentinel($0.key, patterns: patterns)
            || containsSentinel($0.value, patterns: patterns) }
    }
    if let array = value as? [Any] { return array.contains { containsSentinel($0, patterns: patterns) } }
    return false
}

func readUnpermittedTarget() throws {
    guard let line = readLine(), let ref = Data(base64Encoded: line), !ref.isEmpty else {
        throw AuditError.failure("invalid-synthetic-reference")
    }
    // An independent positive control proves this reader's own Data Protection
    // Keychain is usable. A broken session/keybag must never count as isolation.
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecUseDataProtectionKeychain as String: true,
        kSecAttrSynchronizable as String: false,
        kSecAttrService as String: "com.ratrun.sstpclient.audit.control",
        kSecAttrAccount as String: UUID().uuidString,
        kSecAttrAccessGroup as String: ownGroup,
    ]
    var add = query
    let bytes = Data("synthetic-reader-control".utf8)
    add[kSecValueData as String] = bytes
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    add[kSecReturnPersistentRef as String] = true
    var output: CFTypeRef?
    let added = SecItemAdd(add as CFDictionary, &output)
    try require(added == errSecSuccess, "reader-control-add-status=\(added)")
    var deleted = false
    defer { if !deleted { _ = SecItemDelete(query as CFDictionary) } }
    guard let ownRef = output as? Data else { throw AuditError.failure("reader-control-reference") }
    let ownRead = copyByReference(ownRef, attributes: false)
    try require(ownRead.0 == errSecSuccess && ownRead.1 as? Data == bytes, "reader-control-read")
    print("reader-own-keychain-positive=PASS")

    let attributeResult = copyByReference(ref, attributes: true)
    let dataResult = copyByReference(ref, attributes: false)
    print("target-attributes-status=\(attributeResult.0)")
    print("target-data-status=\(dataResult.0)")
    // Missing entitlement, unavailable keychain, interaction denied, and invalid
    // query are inconclusive here. Require a healthy reader with this exact target
    // hidden, bracketed by the owner's positive controls.
    try require(attributeResult.0 == errSecItemNotFound && dataResult.0 == errSecItemNotFound,
                "target-not-hidden-or-inconclusive")
    try require(attributeResult.1 == nil && dataResult.1 == nil, "target-returned-content")
    let removed = SecItemDelete(query as CFDictionary)
    try require(removed == errSecSuccess, "reader-cleanup-status=\(removed)")
    deleted = true
    try require(copyByReference(ownRef, attributes: false).0 == errSecItemNotFound,
                "reader-cleanup-unverified")
    print("reader-cleanup=PASS")
}

func ownerAudit(reader: String) throws {
    let id = UUID()
    let username = "synthetic-isolation-user-\(id.uuidString)"
    var secret = Array("synthetic-isolation-password".utf8)
    var cleanupVerified = false
    defer {
        if !cleanupVerified {
            do { try KeychainCredentialStore.delete(profileID: id, scope: .production) }
            catch { print("owner-cleanup=UNVERIFIED synthetic-generation=\(id.uuidString)") }
        }
    }
    let ref = try KeychainCredentialStore.store(profileID: id, username: username,
                                                secret: &secret, scope: .production)
    func positive(_ stage: String) throws {
        var value = try KeychainCredentialStore.resolve(persistentReference: ref,
            expectedUsername: username, scope: .production)
        defer { for i in value.secret.indices { value.secret[i] = 0 } }
        try require(value.username == username && value.secret == Array("synthetic-isolation-password".utf8),
                    "owner-positive-mismatch")
        print("owner-positive-\(stage)=PASS")
    }
    try positive("before")
    let attributes = copyByReference(ref, attributes: true)
    let rawSentinels = [Data(username.utf8), Data("synthetic-isolation-password".utf8)]
    let patterns = rawSentinels + rawSentinels.map { Data($0.base64EncodedString().utf8) }
    // Detect UTF-8 Data as well as String attributes; dictionary descriptions can
    // render Data as hexadecimal and conceal a plaintext metadata leak.
    try require(containsSentinel(["nested": [rawSentinels[0]]], patterns: patterns)
                && containsSentinel(username, patterns: patterns), "sentinel-detector-positive")
    guard let dictionary = attributes.1 as? [String: Any] else {
        throw AuditError.failure("metadata-not-observable")
    }
    try require(attributes.0 == errSecSuccess && !containsSentinel(dictionary, patterns: patterns),
                "metadata-leak")
    print("metadata-sentinel-absent=PASS")

    let process = Process()
    process.executableURL = URL(fileURLWithPath: reader)
    process.arguments = ["reader"]
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = output
    try process.run()
    try input.fileHandleForWriting.write(contentsOf: Data((ref.base64EncodedString() + "\n").utf8))
    try input.fileHandleForWriting.close()
    let deadline = Date().addingTimeInterval(20)
    while process.isRunning && Date() < deadline { usleep(20_000) }
    if process.isRunning {
        process.terminate()
        throw AuditError.failure("reader-timeout")
    }
    process.waitUntilExit()
    let readerOutput = output.fileHandleForReading.readDataToEndOfFile()
    print(String(decoding: readerOutput, as: UTF8.self), terminator: "")
    try require(process.terminationReason == .exit && process.terminationStatus == 0, "reader-failed")
    try positive("after")
    try KeychainCredentialStore.delete(profileID: id, scope: .production)
    try require(try !KeychainCredentialStore.credentialExists(profileID: id, scope: .production),
                "owner-cleanup-unverified")
    cleanupVerified = true
    print("owner-cleanup=PASS")
}

do {
    try require(getuid() != 0, "must-run-as-login-user-not-root")
    if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "reader" {
        try readUnpermittedTarget()
    } else if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "owner" {
        try ownerAudit(reader: CommandLine.arguments[2])
        print("SAME_USER_ISOLATION=PASS (not cross-user or appex proof)")
    } else {
        throw AuditError.failure("usage-owner-reader-path-or-reader-stdin")
    }
} catch AuditError.failure(let label) {
    print("FAIL \(label)")
    exit(1)
} catch let KeychainCredentialError.status(status, operation: operation) {
    print("FAIL keychain-status=\(status) operation=\(operation)")
    exit(1)
} catch {
    print("FAIL unclassified-error (no values logged)")
    exit(1)
}
