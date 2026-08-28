// decoy 側: capability を渡せばビルドは通る。
// これが通らないなら上のターゲットの失敗は「ゲートが効いている証拠」ではなく
// 「fixture 自体が壊れている証拠」になってしまう（0 件走査の緑と同種の罠）。
import SSTPCore

public enum CallWithCapability {
    public static func attempt() throws -> PAPClient? {
        guard let consent = PAPConsent.grant(server: "sstp.example.invalid",
                                             typedPhrase: PAPConsent.requiredPhrase) else {
            return nil
        }
        return try PAPClient(
            consent: consent,
            server: "sstp.example.invalid",
            credentials: InMemoryCredentialProvider(username: "test", syntheticPassword: "synthetic"),
            identifier: 1)
    }
}
