// OnceGateTests.swift — 継続を 1 度だけ resume するための印（provider の回線待ち）。

import Foundation
import XCTest
@testable import SSTPTunnelKit

final class OnceGateTests: XCTestCase {

    func testClaimSucceedsExactlyOnce() {
        let gate = OnceGate()
        XCTAssertTrue(gate.claim())
        XCTAssertFalse(gate.claim())
        XCTAssertFalse(gate.claim())
    }

    func testCancelBeforeTheHandlerIsInstalledStillRunsIt() {
        let gate = OnceGate()
        gate.cancel()
        var ran = 0
        gate.onCancel = { ran += 1 }
        XCTAssertEqual(ran, 1, "取り消しの後に付けた handler が呼ばれない（待ちが終わらない）")
    }

    func testCancelAfterTheHandlerIsInstalledRunsIt() {
        let gate = OnceGate()
        var ran = 0
        gate.onCancel = { ran += 1 }
        gate.cancel()
        XCTAssertEqual(ran, 1)
    }

    func testConcurrentClaimsAndCancelsResumeExactlyOnce() {
        for _ in 0..<200 {
            let gate = OnceGate()
            let lock = NSLock()
            var resumed = 0
            gate.onCancel = { if gate.claim() { lock.withLock { resumed += 1 } } }
            DispatchQueue.concurrentPerform(iterations: 8) { i in
                if i % 2 == 0 { gate.cancel() } else if gate.claim() { lock.withLock { resumed += 1 } }
            }
            XCTAssertEqual(resumed, 1)
        }
    }

    /// handler は claim 後に捨てる（gate ⇄ handler の循環参照を残さない）。
    func testTheHandlerIsReleasedAfterTheGateIsClaimed() {
        weak var weakGate: OnceGate?
        do {
            let gate = OnceGate()
            weakGate = gate
            gate.onCancel = { _ = gate.claim() }
            _ = gate.claim()
        }
        XCTAssertNil(weakGate, "gate が解放されない（循環参照）")
    }

    /// claim の後に付けた handler は保持しない（後から付けても循環参照を作らない）。
    func testAHandlerSetAfterClaimIsNotRetained() {
        weak var weakGate: OnceGate?
        do {
            let gate = OnceGate()
            weakGate = gate
            _ = gate.claim()
            gate.onCancel = { _ = gate.claim() }
        }
        XCTAssertNil(weakGate, "claim 後に付けた handler が gate を保持している")
    }
}
