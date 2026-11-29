// NetworkPathWatcher.swift — この Mac にネットワークがあるか（自動再接続の待機に使う）。
//
// ★ 実測（2026-10-03）: Wi-Fi が切れている間に出した再接続の試行は、NE が 2 ms で
//   「No network available」として打ち切る。そのまま 5 回の上限を消費し、約 90 秒を
//   超える断では、Wi-Fi が戻っても自動で戻らなかった。ネットワークが無いと分かって
//   いる間は試行を出さずに待つため、OS の経路状態をここで観測する。
//
// ★ 値は 3 値（nil = まだ分からない）。分からないことを「無い」と読むと永久に待ち、
//   「ある」と読むと従来どおり試行する。呼び出し側は nil を「待たない」に倒す。

import Foundation
import Network

@MainActor
final class NetworkPathWatcher {
    /// 直近に観測した経路が使えるか。まだ観測していなければ nil。
    private(set) var isSatisfied: Bool?
    /// 値が変わったときに呼ぶ（MainActor 上）。
    var onChange: ((Bool?) -> Void)?

    private let monitor = NWPathMonitor()
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        // ★ メインキューで受ける。更新ごとに Task を作ると順序が保証されず、
        //   古い「無い」が最後に残って、復帰を永久に待ちうる（self-audit P3）。
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            MainActor.assumeIsolated {
                guard let self, self.isSatisfied != satisfied else { return }
                self.isSatisfied = satisfied
                self.onChange?(satisfied)
            }
        }
        monitor.start(queue: .main)
    }

    deinit {
        monitor.cancel()
    }
}

/// `SessionCoordinator` の継ぎ目（計画 B WP10）。
extension NetworkPathWatcher: NetworkReachability {}
