// D3 の違反そのもの: 同意型 (`PlaintextPasswordUse`) を渡さずに PAP を呼ぶ。
// **このファイルはコンパイルが通ってはならない。**
// 通ったら PAP のゲートが壊れている（= 平文パスワードが同意なしで出せる）。
import SSTPCore

public enum CallWithoutCapability {
    public static func attempt() throws -> PAPClient {
        // consent: 引数を意図的に省略している。
        try PAPClient(
            server: "sstp.example.invalid",
            credentials: InMemoryCredentialProvider(username: "test", syntheticPassword: "synthetic"),
            identifier: 1)
    }
}
