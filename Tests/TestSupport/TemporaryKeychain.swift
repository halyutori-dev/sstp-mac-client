// TemporaryKeychain.swift — テスト専用の一時キーチェーン helper。
//
// ★ login キーチェーンには一切触れない。`SecKeychainCreate` で temp dir に
//   ファイル型キーチェーンを作り、使い終わったら `SecKeychainDelete` する。
//   `KeychainCredentialStoreTests` はこの keychain を `KeychainScope.keychain`
//   に渡す（production scope は使わない — pin テストが固定する）。
//
// ★ `SecKeychainCreate` は deprecated 警告が出るが、無視してよい（計画 §3）。
//   `Package.swift` は warnings-as-errors ではないので、ビルドは通る。
//   これが将来 API 撤去で消えたら、L1 (`swift test`) が赤になって知らせる。

#if os(macOS)
import Foundation
import Security

enum TemporaryKeychainError: Error {
    case status(OSStatus, operation: String)
}

/// テストごとに使い捨てる、ファイル型の一時キーチェーン。
/// `XCTestCase.tearDown` から必ず `remove()` を呼ぶこと。
public final class TemporaryKeychain {

    public let keychain: SecKeychain
    private let directory: URL

    public init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sstp-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let path = directory.appendingPathComponent("t.keychain-db").path

        // 合成値。login キーチェーンには絶対に使わない・保存しない値。
        let password = Array("temp-keychain-DO-NOT-LEAK-\(UUID().uuidString)".utf8)

        var created: SecKeychain?
        let createStatus = password.withUnsafeBufferPointer { buf in
            SecKeychainCreate(path, UInt32(buf.count), buf.baseAddress, false, nil, &created)
        }
        guard createStatus == errSecSuccess, let created else {
            throw TemporaryKeychainError.status(createStatus, operation: "SecKeychainCreate")
        }

        let unlockStatus = password.withUnsafeBufferPointer { buf in
            SecKeychainUnlock(created, UInt32(buf.count), buf.baseAddress, true)
        }
        guard unlockStatus == errSecSuccess else {
            SecKeychainDelete(created)
            throw TemporaryKeychainError.status(unlockStatus, operation: "SecKeychainUnlock")
        }

        keychain = created
    }

    /// テストの `tearDown` で必ず呼ぶ。二重呼び出しは安全（失敗しても無視する）。
    public func remove() {
        SecKeychainDelete(keychain)
        try? FileManager.default.removeItem(at: directory)
    }
}
#endif
