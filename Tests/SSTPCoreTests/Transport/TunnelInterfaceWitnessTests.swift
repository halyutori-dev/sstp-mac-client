// TunnelInterfaceWitnessTests.swift — 「払い出されたアドレス」を**独立に観測する**選別。
//
// ★ なぜ拡張の自己申告をやめたか。3 つの経路を実測で潰した:
//
//   1. 共有 App Group の `UserDefaults` — 拡張は root なので実体が
//      `/var/root/Library/Group Containers/…` になり、アプリからは読めない。
//   2. `sendProviderMessage` / `handleAppMessage` — `connecting` でも `connected` でも
//      completion が nil で返り、拡張側のログ行が一度も出ない（未達）。
//   3. root が利用者の group container へ直接ファイルを書く — **EPERM**。
//      root でも拡張自身の sandbox が自分のコンテナ外への書き込みを止める
//      （実測のエラー: NSCocoaErrorDomain 513 / NSPOSIXErrorDomain 1）。
//
//   ⇒ 経路が無いなら**報告を待たない**。アドレスは utun に載っているのだから、
//     アプリがシステムに直接聞く。これは自己申告より強い証拠でもある
//     （「インターフェースに実際に載っている」ことまで確かめている）。
//
// ★ どの utun が自分のものかを**推測しない**。接続を始める前に一覧を取り、
//   接続後に差分を取る。増えた 1 つが自分のもの。曖昧なら「不明」と言う。
//   このファイルはその選別（純関数）を固定する。

import XCTest
@testable import SSTPCore

final class TunnelInterfaceWitnessTests: XCTestCase {

    private func iface(_ name: String, _ address: String, mtu: Int = 1400) -> IPv4Interface {
        IPv4Interface(name: name, address: address, mtu: mtu)
    }

    // MARK: - 1. 一意に増えたものが自分のもの

    func testASingleNewlyAppearedInterfaceIsSelected() {
        let before = [iface("utun0", "10.0.0.1", mtu: 1500)]
        let after = before + [iface("utun10", "10.255.0.16")]
        XCTAssertEqual(TunnelInterfaceWitness.newlyAppeared(before: before, after: after,
                                                            preferringMTU: 1400)?.address,
                       "10.255.0.16")
    }

    /// 増えていなければ nil。**前からあったものを「自分のもの」と言わない。**
    func testNothingNewYieldsNoWitnessRatherThanTheFirstInterface() {
        let both = [iface("utun0", "10.0.0.1", mtu: 1500), iface("utun1", "10.1.0.1", mtu: 1380)]
        XCTAssertNil(TunnelInterfaceWitness.newlyAppeared(before: both, after: both,
                                                          preferringMTU: 1400))
    }

    /// 同じ名前でもアドレスが変わったら「新しく載った」と見る
    /// （再接続で utun の番号が再利用されるので、名前だけで判定すると取りこぼす）。
    func testTheSameInterfaceWithANewAddressCountsAsNewlyAppeared() {
        let before = [iface("utun10", "10.255.0.9")]
        let after = [iface("utun10", "10.255.0.16")]
        XCTAssertEqual(TunnelInterfaceWitness.newlyAppeared(before: before, after: after,
                                                            preferringMTU: 1400)?.address,
                       "10.255.0.16")
    }

    // MARK: - 2. ★曖昧なら「不明」— 当てにいかない

    /// 2 つ増えて、MTU がどちらも一致するなら**選べない**。
    /// ここで片方を選ぶと、他の VPN のアドレスを自分のものとして画面に出しうる。
    func testTwoNewInterfacesWithTheSameMTUAreAmbiguousAndYieldNoWitness() {
        let before: [IPv4Interface] = []
        let after = [iface("utun10", "10.255.0.16"), iface("utun11", "192.168.99.5")]
        XCTAssertNil(TunnelInterfaceWitness.newlyAppeared(before: before, after: after,
                                                          preferringMTU: 1400),
                     "2 つ増えたのにどちらかを自分のものと断定している")
    }

    /// 2 つ増えても、MTU が一致するのが 1 つだけなら**それ**（自分の設定値で絞れる）。
    func testTheMTUWeConfiguredDisambiguatesTwoNewInterfaces() {
        let before: [IPv4Interface] = []
        let after = [iface("utun10", "10.255.0.16", mtu: 1400),
                     iface("utun11", "192.168.99.5", mtu: 1380)]
        XCTAssertEqual(TunnelInterfaceWitness.newlyAppeared(before: before, after: after,
                                                            preferringMTU: 1400)?.address,
                       "10.255.0.16")
    }

    /// MTU の指定が無ければ、複数増えている限り曖昧のまま（勝手に先頭を採らない）。
    func testWithoutAnMTUHintMultipleNewInterfacesStayAmbiguous() {
        let after = [iface("utun10", "10.255.0.16", mtu: 1400),
                     iface("utun11", "192.168.99.5", mtu: 1380)]
        XCTAssertNil(TunnelInterfaceWitness.newlyAppeared(before: [], after: after,
                                                          preferringMTU: nil))
    }

    // MARK: - 3. 除外

    /// ループバックやリンクローカルは utun でも自分のトンネルではない。
    func testLoopbackAndLinkLocalAndNonUtunInterfacesAreIgnored() {
        let after = [iface("lo0", "127.0.0.1"),
                     iface("en0", "192.168.8.20", mtu: 1500),
                     iface("utun10", "169.254.1.1")]
        XCTAssertNil(TunnelInterfaceWitness.newlyAppeared(before: [], after: after,
                                                          preferringMTU: 1400),
                     "自分のトンネルでないものを witness にしている")
    }

    func testAUtunWithARoutableAddressIsAccepted() {
        let after = [iface("lo0", "127.0.0.1"), iface("utun10", "10.255.0.16")]
        XCTAssertEqual(TunnelInterfaceWitness.newlyAppeared(before: [], after: after,
                                                            preferringMTU: 1400)?.address,
                       "10.255.0.16")
    }

    // MARK: - 4. 実システムの読み取り（形だけ確認する）

    /// `current()` が**実際に何かを返す**こと。0 件を緑にしない。
    /// この Mac には必ず `lo0` があるので、下限は保証できる。
    func testReadingTheSystemInterfacesReturnsSomething() {
        let all = TunnelInterfaceWitness.current()
        XCTAssertFalse(all.isEmpty, "getifaddrs が 1 件も返さない（読めていない）")
        XCTAssertTrue(all.contains { $0.name == "lo0" }, "lo0 が無い: \(all.map(\.name))")
        for i in all {
            XCTAssertFalse(i.address.isEmpty)
            XCTAssertGreaterThan(i.mtu, 0, "\(i.name) の MTU が取れていない")
        }
    }

    /// 選別が `current()` の実出力に対しても壊れないこと（差分ゼロ = nil）。
    func testTheSelectorOnRealInterfacesWithNoChangeYieldsNoWitness() {
        let now = TunnelInterfaceWitness.current()
        XCTAssertNil(TunnelInterfaceWitness.newlyAppeared(before: now, after: now,
                                                          preferringMTU: 1400))
    }
}

// MARK: - 5. 基準が無いときの代替（アプリ再起動 × トンネル継続）

extension TunnelInterfaceWitnessTests {

    private func i(_ name: String, _ address: String, mtu: Int) -> IPv4Interface {
        IPv4Interface(name: name, address: address, mtu: mtu)
    }

    /// MTU が一致する候補がちょうど 1 つなら受け入れる。
    func testASoleCandidateWithOurMTUIsAcceptedWhenThereIsNoBaseline() {
        let now = [i("lo0", "127.0.0.1", mtu: 16384),
                   i("en0", "192.168.8.20", mtu: 1500),
                   i("utun3", "10.1.0.1", mtu: 1380),
                   i("utun10", "10.255.0.16", mtu: 1400)]
        XCTAssertEqual(TunnelInterfaceWitness.soleCandidate(in: now, matchingMTU: 1400)?.address,
                       "10.255.0.16")
    }

    /// ★ 2 つ以上一致したら**選ばない**。他の VPN のアドレスを自分のものにしない。
    func testTwoCandidatesWithOurMTUYieldNothingRatherThanAGuess() {
        let now = [i("utun10", "10.255.0.16", mtu: 1400),
                   i("utun11", "172.16.0.5", mtu: 1400)]
        XCTAssertNil(TunnelInterfaceWitness.soleCandidate(in: now, matchingMTU: 1400),
                     "MTU が同じ候補が 2 つあるのに片方を自分のものと断定している")
    }

    /// 一致が 0 なら nil（別の MTU の utun を拾わない）。
    func testNoCandidateWithOurMTUYieldsNothing() {
        let now = [i("utun3", "10.1.0.1", mtu: 1380), i("en0", "192.168.8.20", mtu: 1500)]
        XCTAssertNil(TunnelInterfaceWitness.soleCandidate(in: now, matchingMTU: 1400))
    }

    /// 除外規則は差分側と共通（ループバック・リンクローカル・非 utun を拾わない）。
    func testTheFallbackAppliesTheSameExclusions() {
        let now = [i("lo0", "127.0.0.1", mtu: 1400),
                   i("en0", "192.168.8.20", mtu: 1400),
                   i("utun10", "169.254.9.9", mtu: 1400)]
        XCTAssertNil(TunnelInterfaceWitness.soleCandidate(in: now, matchingMTU: 1400),
                     "除外すべきものを候補にしている")
    }
}

// MARK: - 6. ★判定の全体（diff → 基準なし/差分なしのときの代替）

extension TunnelInterfaceWitnessTests {

    /// ★ 実測した欠陥（2026-08-30）:
    ///   SoftEther は毎回**同じアドレス**（10.255.0.16）を払い出し、macOS は
    ///   utun 番号を**再利用する**。再接続の直前にまだ古い utun が残っていると、
    ///   接続後の `(utun10, 10.255.0.16)` が接続前の一覧にも**同じ組で存在**し、
    ///   「新しく載った」と判定できない → 画面が「範囲不明」になった。
    ///   （実測: 再接続 drill で `セッション確立（範囲不明 のみ）` と表示された）
    ///
    ///   差分が取れないときは、基準が無いときと同じ保守的な代替に落ちる:
    ///   **自分の MTU を持つ候補がちょうど 1 つならそれ**。
    func testAReusedInterfaceNameAndAddressStillResolvesThroughTheFallback() {
        let same = [i("utun10", "10.255.0.16", mtu: 1400)]
        // 差分だけでは見えない。
        XCTAssertNil(TunnelInterfaceWitness.newlyAppeared(before: same, after: same,
                                                          preferringMTU: 1400))
        // 判定の全体では解決する。
        XCTAssertEqual(TunnelInterfaceWitness.resolve(before: same, after: same,
                                                      matchingMTU: 1400)?.address,
                       "10.255.0.16")
    }

    /// 差分が取れるときは**差分を優先**する（代替に頼らない）。
    /// 他の VPN が同じ MTU で上がっていても、差分が一意ならこちらが勝つ。
    func testTheDiffTakesPrecedenceOverTheFallback() {
        let before = [i("utun9", "172.16.0.5", mtu: 1400)]
        let after = before + [i("utun10", "10.255.0.16", mtu: 1400)]
        // 代替単独では 2 本一致するので決められない。
        XCTAssertNil(TunnelInterfaceWitness.soleCandidate(in: after, matchingMTU: 1400))
        // 差分なら一意に決まる。
        XCTAssertEqual(TunnelInterfaceWitness.resolve(before: before, after: after,
                                                      matchingMTU: 1400)?.address,
                       "10.255.0.16")
    }

    /// 差分も代替も決められないなら nil（**当てにいかない**）。
    func testWhenNeitherTheDiffNorTheFallbackCanDecideItYieldsNothing() {
        let same = [i("utun10", "10.255.0.16", mtu: 1400),
                    i("utun11", "172.16.0.5", mtu: 1400)]
        XCTAssertNil(TunnelInterfaceWitness.resolve(before: same, after: same,
                                                    matchingMTU: 1400),
                     "MTU 一致が 2 本あるのに 1 本を自分のものと断定している")
    }

    /// 基準が無い場合も同じ入口で扱える。
    func testResolveWithoutABaselineUsesTheFallback() {
        let now = [i("lo0", "127.0.0.1", mtu: 16384),
                   i("utun10", "10.255.0.16", mtu: 1400)]
        XCTAssertEqual(TunnelInterfaceWitness.resolve(before: nil, after: now,
                                                      matchingMTU: 1400)?.address,
                       "10.255.0.16")
    }

    /// 候補が 1 つも無ければ nil。
    func testResolveWithNoCandidatesYieldsNothing() {
        let now = [i("en0", "192.168.8.20", mtu: 1500)]
        XCTAssertNil(TunnelInterfaceWitness.resolve(before: nil, after: now, matchingMTU: 1400))
        XCTAssertNil(TunnelInterfaceWitness.resolve(before: [], after: now, matchingMTU: 1400))
    }
}
