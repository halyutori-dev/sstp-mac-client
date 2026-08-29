// ProviderStatusChannel.swift — 拡張 → アプリへ「最後の失敗理由」を渡す経路。
//
// ★ なぜ要るか（実測で踏んだ）: トンネルが失敗したとき、アプリは
//   `NEVPNStatus` が `.disconnected` に戻ったことしか分からない。**理由は拡張の
//   プロセス内にしかない。** 何も出さないと画面は「未接続」に戻るだけで、
//   利用者から見ると「押したけど何も起きなかった」になる（黙った失敗）。
//   適当なエラーコードで埋めるのも駄目で、実際にやってみたら
//   「サーバ側で SSTP が有効か確認してください」と**誤誘導**する文言が出た。
//
// ★ 使う経路: 共有 App Group の `UserDefaults`。アプリと拡張は
//   `com.apple.security.application-groups` で同じグループを持つので読み書きできる。
//   `sendProviderMessage` は `connecting` の段では通らないので使えない（実測）。
//
// ★ ここに**秘密を書いてはならない**。理由文は `SSTPLadder.sanitize` を通った
//   診断文字列だけ（payload のバイトを含まない）。長さも上限で切る。

import Foundation

public enum ProviderStatusChannel {

    /// アプリと拡張が共有する App Group。entitlements の
    /// `com.apple.security.application-groups` と一致していなければならない。
    public static let appGroup = "2U5G544JTD.com.ratrun.sstpclient"

    private static let reasonKey = "lastFailureReason"
    private static let atKey = "lastFailureAt"
    /// 理由文の上限。診断に必要なのは短い一行で、長い文字列は UI を壊すだけ。
    public static let maxReasonLength = 240

    private static var store: UserDefaults? { UserDefaults(suiteName: appGroup) }

    /// 拡張が書く。**秘密を渡してはならない**（呼び出し側の責務）。
    public static func recordFailure(_ reason: String, at date: Date) {
        guard let store else { return }
        // ★ 空（や空白だけ）は**記録しない**。`SSTPLadder.sanitize("")` は
        //   "unspecified" を返すので、そのまま流すと「unspecified」という
        //   無意味な理由が画面に出る（テストが捕まえた）。理由が無いなら黙る。
        guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var text = SSTPLadder.sanitize(reason)
        if text.count > maxReasonLength { text = String(text.prefix(maxReasonLength)) + "…" }
        store.set(text, forKey: reasonKey)
        store.set(date.timeIntervalSince1970, forKey: atKey)
    }

    public struct Failure: Sendable, Equatable {
        public let reason: String
        public let at: Date
    }

    /// アプリが読む。`freshWithin` より古い記録は**返さない**
    /// （前回の接続の理由を今回の失敗として見せないため）。
    public static func lastFailure(freshWithin: TimeInterval = 120,
                                   now: Date = Date()) -> Failure? {
        guard let store,
              let reason = store.string(forKey: reasonKey), !reason.isEmpty else { return nil }
        let at = Date(timeIntervalSince1970: store.double(forKey: atKey))
        guard now.timeIntervalSince(at) <= freshWithin, at <= now.addingTimeInterval(5) else {
            return nil
        }
        return Failure(reason: reason, at: at)
    }

    /// 次の接続の前に消す。消さないと古い理由が新しい失敗として出る。
    public static func clear() {
        guard let store else { return }
        store.removeObject(forKey: reasonKey)
        store.removeObject(forKey: atKey)
    }
}
