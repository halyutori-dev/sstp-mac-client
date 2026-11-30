// IPv4PacketQueue.swift — トンネル内 IPv4 の送信キュー。
//
// なぜ独立した型か: 生産者は NE の `packetFlow.readPackets` コールバック（NE 側の任意の
// キュー）、消費者は `SSTPSessionDriver.run()` のループ（別のタスク）。driver 自身を
// スレッド越しに触らせるより、**Sendable な箱を 1 つ挟む**方が境界が明示的で安全。
//
// ★ 上限を持つ。無制限に伸ばすと、トンネルが詰まったとき（相手が読まない・回線が
//   落ちた）にメモリを食い潰す。溢れたら**捨てて数える**。捨てたことを黙って隠さない。
//   IP は本来 best-effort なので、詰まったら落とすのが正しい振る舞い。

import Foundation

public final class IPv4PacketQueue: @unchecked Sendable {

    /// 保持できるパケット数の上限。
    public let capacity: Int
    /// 1 パケットの上限。`SSTPLimits.maxIPPacket` を超えるものは載せない。
    public static var maxPacketSize: Int { SSTPLimits.maxIPPacket }

    private let lock = NSLock()
    private var items: [[UInt8]] = []
    private var droppedOverflow = 0
    private var droppedOversize = 0
    private var accepted = 0

    public init(capacity: Int = 256) {
        precondition(capacity > 0, "capacity は 1 以上")
        self.capacity = capacity
    }

    /// 積む。載せられなかったら false を返し、理由別に数える。
    @discardableResult
    public func enqueue(_ packet: [UInt8]) -> Bool {
        // 空パケットは PPP に載せる意味が無い。**parse 前に弾く**。
        guard !packet.isEmpty else {
            lock.lock(); droppedOversize += 1; lock.unlock()
            return false
        }
        guard packet.count <= Self.maxPacketSize else {
            lock.lock(); droppedOversize += 1; lock.unlock()
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        guard items.count < capacity else {
            droppedOverflow += 1
            return false
        }
        items.append(packet)
        accepted += 1
        return true
    }

    /// 最大 `max` 件取り出す。**FIFO**（IP の順序を無用に入れ替えない）。
    public func drain(max: Int) -> [[UInt8]] {
        guard max > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard !items.isEmpty else { return [] }
        let n = Swift.min(max, items.count)
        let out = Array(items.prefix(n))
        items.removeFirst(n)
        return out
    }

    /// 積まれているパケットを全部捨てる（自動再接続: 回線断の間に溜まった古いパケットを
    /// 新しいセッションへ流さない）。件数の統計は残す。
    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        items.removeAll()
    }

    public struct Stats: Sendable, Equatable {
        public let queued: Int
        public let accepted: Int
        public let droppedOverflow: Int
        public let droppedOversize: Int
    }

    public var stats: Stats {
        lock.lock()
        defer { lock.unlock() }
        return Stats(queued: items.count, accepted: accepted,
                     droppedOverflow: droppedOverflow, droppedOversize: droppedOversize)
    }
}
