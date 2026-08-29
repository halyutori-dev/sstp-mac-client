// TunnelInterfaceWitness.swift — 払い出されたアドレスを**アプリが独立に観測する**。
//
// ★ なぜ拡張の自己申告をやめたか。3 つの経路を実測で潰した（2026-08-29）:
//
//   1. 共有 App Group の `UserDefaults`
//      拡張は root で動くので実体が `/var/root/Library/Group Containers/…` になる。
//      アプリは利用者として動くので読めない。
//      実測: root 側にはディレクトリが存在し、利用者側の Preferences は空。
//
//   2. `sendProviderMessage` / `handleAppMessage`
//      `connecting` でも `connected` でも completion が nil で返り、
//      拡張側の `handleAppMessage` のログ行が**一度も出ない**（未達）。
//
//   3. root が利用者の group container へ直接ファイルを書く
//      **EPERM**。root でも「拡張自身の sandbox」が自分のコンテナ外への書き込みを止める。
//      実測エラー: NSCocoaErrorDomain 513 / NSPOSIXErrorDomain 1 (Operation not permitted)。
//
//   ⇒ 経路が無いなら報告を待たない。アドレスは utun に**実際に載っている**のだから、
//     アプリがシステムへ直接聞く。これは自己申告より強い証拠でもある
//     （「インターフェースに載っている」ことまで確かめている）。
//
// ★ どの utun が自分のものかを**推測しない**。接続を始める前に一覧を取り、接続後に
//   差分を取る。増えた 1 つが自分のもの。曖昧なら nil を返して「不明」と言わせる。
//   ここで当てにいくと、他の VPN のアドレスを自分のものとして画面に出しうる。

import Foundation

public struct IPv4Interface: Sendable, Equatable, Hashable {
    public let name: String
    public let address: String
    public let mtu: Int

    public init(name: String, address: String, mtu: Int) {
        self.name = name
        self.address = address
        self.mtu = mtu
    }
}

public enum TunnelInterfaceWitness {

    /// この実装が utun に載せる MTU。プロバイダの設定値と一致していなければならない
    /// （曖昧さの解消に使うので、ズレると絞れなくなる）。
    public static let tunnelMTU = 1400

    /// いま IPv4 アドレスが載っているインターフェースの一覧。
    public static func current() -> [IPv4Interface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let start = head else { return [] }
        defer { freeifaddrs(head) }

        // MTU は ifaddrs から直接は取れないので、名前 → MTU を先に引く。
        var mtus: [String: Int] = [:]
        var out: [IPv4Interface] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = start
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard let sa = entry.pointee.ifa_addr else { continue }
            if sa.pointee.sa_family == UInt8(AF_LINK),
               let data = entry.pointee.ifa_data {
                mtus[name] = Int(data.assumingMemoryBound(to: if_data.self).pointee.ifi_mtu)
                continue
            }
            guard sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr
            }
            guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil,
                  let text = String(validatingCString: buffer), !text.isEmpty else { continue }
            out.append(IPv4Interface(name: name, address: text, mtu: 0))
        }
        // MTU を後から埋める（AF_LINK の行が先に来る保証は無い）。
        return out.map { IPv4Interface(name: $0.name, address: $0.address,
                                       mtu: mtus[$0.name] ?? 0) }
    }

    /// 自分のトンネルの候補になりうるか。
    /// `utun` で、かつルーティング可能なアドレスが載っているものだけ。
    static func isCandidate(_ i: IPv4Interface) -> Bool {
        guard i.name.hasPrefix("utun") else { return false }
        guard !i.address.hasPrefix("127."), !i.address.hasPrefix("169.254.") else { return false }
        return !i.address.isEmpty
    }

    /// **判定の入口。** 差分を優先し、決められなければ保守的な代替へ落ちる。
    ///
    /// ★ なぜ代替へ落ちる必要があるか（実測、2026-08-30）:
    ///   SoftEther は毎回**同じアドレス**を払い出し、macOS は utun 番号を
    ///   **再利用する**。再接続の直前にまだ古い utun が残っていると、接続後の
    ///   `(utun10, 10.255.0.16)` が接続前の一覧にも同じ組で存在し、差分では
    ///   「新しく載った」と判定できない。画面が「範囲不明」になった。
    ///
    /// - Parameter before: 接続開始前の一覧。`nil` は「基準が無い」
    ///   （アプリを再起動したがトンネルは生きていた等）。
    public static func resolve(before: [IPv4Interface]?,
                               after: [IPv4Interface],
                               matchingMTU mtu: Int) -> IPv4Interface? {
        if let before,
           let witness = newlyAppeared(before: before, after: after, preferringMTU: mtu) {
            return witness
        }
        // 差分で決められない（基準が無い / 名前もアドレスも同じで新しく見えない）。
        // **自分の MTU を持つ候補がちょうど 1 つ**のときだけ受け入れる。
        return soleCandidate(in: after, matchingMTU: mtu)
    }

    /// 基準（接続開始前の一覧）が無いときの代替。
    ///
    /// ★ いつ起きるか: **アプリを再起動したが、トンネルは上がったまま**のとき
    ///   （メニューバー常駐アプリなので普通に起こる）。差分の基準が無い。
    ///
    /// ★ それでも当てにいかない。受け入れるのは
    ///   「自分が設定した MTU を持つ候補が**ちょうど 1 つ**」のときだけ。
    ///   0 個でも 2 個以上でも nil を返し、画面には「範囲不明」と言わせる。
    ///   他の VPN のアドレスを自分のものとして出すより、知らないと言う方がよい。
    public static func soleCandidate(in interfaces: [IPv4Interface],
                                     matchingMTU mtu: Int) -> IPv4Interface? {
        let matching = interfaces.filter(isCandidate).filter { $0.mtu == mtu }
        return matching.count == 1 ? matching[0] : nil
    }

    /// **純関数**。接続前後の一覧から「新しく載った自分のトンネル」を選ぶ。
    ///
    /// * 候補が 1 つ → それ
    /// * 候補が 0 つ → nil
    /// * 候補が複数 → `preferringMTU` に一致するものが**ちょうど 1 つ**ならそれ、
    ///   そうでなければ nil（**当てにいかない**）
    ///
    /// 「新しく載った」の単位は `(name, address)` の組。名前だけで見ると、
    /// 再接続で utun の番号が再利用されたときに取りこぼす。
    public static func newlyAppeared(before: [IPv4Interface],
                                     after: [IPv4Interface],
                                     preferringMTU: Int?) -> IPv4Interface? {
        let known = Set(before.map { "\($0.name)|\($0.address)" })
        let fresh = after
            .filter { !known.contains("\($0.name)|\($0.address)") }
            .filter(isCandidate)
        if fresh.count == 1 { return fresh[0] }
        guard fresh.count > 1, let mtu = preferringMTU else { return nil }
        let matching = fresh.filter { $0.mtu == mtu }
        return matching.count == 1 ? matching[0] : nil
    }
}
