// IPv4PacketQueueTests.swift — トンネル内 IPv4 の送信キューの pin。
//
// このキューは「詰まったときに何を捨てるか」を決める場所なので、
// 受け入れと同じ密度で**捨てる経路**を固定する。上限が効いていないキューは
// トンネルが詰まった瞬間にメモリを食い潰す。

import XCTest
@testable import SSTPCore

final class IPv4PacketQueueTests: XCTestCase {

    func testFIFOOrderIsPreserved() {
        let q = IPv4PacketQueue(capacity: 8)
        for i in 1...5 { XCTAssertTrue(q.enqueue([UInt8(i)])) }
        let out = q.drain(max: 10)
        // 順序を入れ替えないこと。IP の順序を無用に崩すと TCP が再送で潰れる。
        XCTAssertEqual(out.map { $0[0] }, [1, 2, 3, 4, 5])
        XCTAssertEqual(q.stats.queued, 0)
    }

    func testDrainRespectsMaxAndLeavesTheRest() {
        let q = IPv4PacketQueue(capacity: 16)
        for i in 1...10 { q.enqueue([UInt8(i)]) }
        let first = q.drain(max: 3)
        XCTAssertEqual(first.map { $0[0] }, [1, 2, 3])
        XCTAssertEqual(q.stats.queued, 7, "残りが消えてはいけない")
        let rest = q.drain(max: 100)
        XCTAssertEqual(rest.map { $0[0] }, [4, 5, 6, 7, 8, 9, 10])
    }

    func testDrainOfEmptyQueueReturnsEmptyAndDoesNotCrash() {
        let q = IPv4PacketQueue(capacity: 4)
        XCTAssertTrue(q.drain(max: 10).isEmpty)
        XCTAssertTrue(q.drain(max: 0).isEmpty)
    }

    /// ★ 上限が実際に効くこと。効いていなければトンネルが詰まった瞬間に
    ///   メモリが伸び続ける。
    func testCapacityIsEnforcedAndOverflowIsCounted() {
        let q = IPv4PacketQueue(capacity: 3)
        XCTAssertTrue(q.enqueue([1]))
        XCTAssertTrue(q.enqueue([2]))
        XCTAssertTrue(q.enqueue([3]))
        XCTAssertFalse(q.enqueue([4]), "上限を超えたら false")
        XCTAssertFalse(q.enqueue([5]))
        let s = q.stats
        XCTAssertEqual(s.queued, 3, "上限を超えて保持してはいけない")
        XCTAssertEqual(s.accepted, 3)
        XCTAssertEqual(s.droppedOverflow, 2, "捨てた件数を数えていなければ黙って落ちる")
        XCTAssertEqual(s.droppedOversize, 0)
    }

    /// 1 パケットの上限。PPP フレームに収まらないものを載せない。
    func testOversizePacketsAreRejectedAndCountedSeparately() {
        let q = IPv4PacketQueue(capacity: 8)
        let limit = IPv4PacketQueue.maxPacketSize
        XCTAssertEqual(limit, SSTPLimits.maxIPPacket, "上限は seam の定数から来ること")

        XCTAssertTrue(q.enqueue([UInt8](repeating: 7, count: limit)), "境界ちょうどは通る")
        XCTAssertFalse(q.enqueue([UInt8](repeating: 7, count: limit + 1)), "境界 +1 は拒否")
        let s = q.stats
        XCTAssertEqual(s.accepted, 1)
        XCTAssertEqual(s.droppedOversize, 1)
        // 溢れと大きすぎるを**別々に**数えること（原因の切り分けに使う）。
        XCTAssertEqual(s.droppedOverflow, 0)
    }

    func testEmptyPacketIsRejected() {
        let q = IPv4PacketQueue(capacity: 4)
        XCTAssertFalse(q.enqueue([]))
        XCTAssertEqual(q.stats.queued, 0)
        XCTAssertEqual(q.stats.droppedOversize, 1)
    }

    /// ★ 実際に別スレッドから積んでも壊れないこと。ロックが無ければここで落ちるか、
    ///   件数が合わなくなる。
    func testConcurrentEnqueueKeepsCountsConsistent() {
        let q = IPv4PacketQueue(capacity: 10_000)
        let threads = 8
        let perThread = 500
        let group = DispatchGroup()
        for t in 0 ..< threads {
            DispatchQueue.global().async(group: group) {
                for i in 0 ..< perThread {
                    q.enqueue([UInt8(truncatingIfNeeded: t), UInt8(truncatingIfNeeded: i)])
                }
            }
        }
        group.wait()
        let s = q.stats
        XCTAssertEqual(s.accepted, threads * perThread)
        XCTAssertEqual(s.queued, threads * perThread)
        XCTAssertEqual(s.droppedOverflow, 0)
    }

    /// 並行に drain しても合計が保存されること（取りこぼし・二重取り出しが無い）。
    func testConcurrentDrainNeitherLosesNorDuplicates() {
        let total = 2_000
        let q = IPv4PacketQueue(capacity: total)
        for i in 0 ..< total { q.enqueue([UInt8(truncatingIfNeeded: i >> 8), UInt8(truncatingIfNeeded: i)]) }

        let lock = NSLock()
        var collected = 0
        let group = DispatchGroup()
        for _ in 0 ..< 6 {
            DispatchQueue.global().async(group: group) {
                while true {
                    let batch = q.drain(max: 17)
                    if batch.isEmpty { break }
                    lock.lock(); collected += batch.count; lock.unlock()
                }
            }
        }
        group.wait()
        XCTAssertEqual(collected, total, "合計が保存されなければ取りこぼしか二重取り出し")
        XCTAssertEqual(q.stats.queued, 0)
    }

    /// IPv4 パケットが PPP プロトコル 0x0021 で包まれること。
    /// 別の番号で包むと相手は黙って捨てるので、症状は「通らない」だけになる。
    func testIPv4IsWrappedAsPPPProtocol0021() throws {
        let payload: [UInt8] = [0x45, 0x00, 0x00, 0x14]   // IPv4 ヘッダの先頭だけ
        let frame = try PPPEnvelope.encode(.ipv4, payload: payload)
        XCTAssertEqual(Array(frame.prefix(4)), [0xFF, 0x03, 0x00, 0x21])
        XCTAssertEqual(Array(frame.dropFirst(4)), payload)
        let back = try PPPEnvelope.decode(frame)
        XCTAssertEqual(back.proto, .ipv4)
        XCTAssertEqual(back.payload, payload)
    }

    func testRemoveAllDiscardsQueuedPacketsAndKeepsCounting() {
        let q = IPv4PacketQueue(capacity: 4)
        XCTAssertTrue(q.enqueue([0x45, 0, 0, 20]))
        XCTAssertTrue(q.enqueue([0x45, 0, 0, 20]))
        q.removeAll()
        XCTAssertEqual(q.drain(max: 10).count, 0)
        XCTAssertTrue(q.enqueue([0x45, 0, 0, 20]), "捨てた後に積めない")
        XCTAssertEqual(q.drain(max: 10).count, 1)
    }
}
