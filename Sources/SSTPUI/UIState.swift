// UIState.swift — W4-1。凍結された契約（リード所有）。他レーンは消費するだけで再定義しない。
//
// ★最重要の設計判断:
//   NetworkExtension を持たない現在のビルドでは、SSTP セッションはユーザ空間で張られる
//   だけで **システムのトラフィックはトンネルを通らない**。ここで「接続済み」と表示したら
//   嘘になる。だから `sessionEstablished` は `routed: Bool` を持ち、routed == false では
//   タイトルとアイコンが必ず変わる。PLAN W4-1 の拒否権
//   「トラフィックが流れていないのに connected と主張してはならない」を、UI 側の善意では
//   なく型とテストで守る。

import Foundation
import SSTPCore

// MARK: - 接続手続きの段

/// 「接続中…」の内訳。SSTPSessionStage（プロトコル側の語彙）を UI 語彙に写す。
public enum ConnectingStage: String, Sendable, Equatable, CaseIterable {
    case tls
    case sstpControl
    case lcp
    case auth
    case ipcp
    case finalizing

    /// 日本語の一行。ユーザーはプロトコル名を知らないので、何を待っているかを書く。
    public var label: String {
        switch self {
        case .tls:         return "サーバへの安全な接続を確立中"
        case .sstpControl: return "SSTP のハンドシェイク中"
        case .lcp:         return "リンクを設定中"
        case .auth:        return "認証中"
        case .ipcp:        return "アドレスを取得中"
        case .finalizing:  return "仕上げ中"
        }
    }

    /// プロトコル側の段からの写像。**新しい段が増えたら網羅性でコンパイルが落ちる**。
    ///
    /// ★`.deadline` は `nil` を返す。あれは D5 の試行予算切れ＝**失敗マーカー**であって
    /// 進捗ではない。`.finalizing` に写すと、タイムアウトが「接続中 / 仕上げ中」と
    /// 描かれて嘘になる（U1 レーンの指摘）。nil を返すことで、呼び出し側は
    /// 「進捗として描けない段がある」ことをコメントではなく型で強制される。
    public static func from(_ s: SSTPSessionStage) -> ConnectingStage? {
        switch s {
        case .tls:                  return .tls
        case .http, .ack:           return .sstpControl
        case .lcp:                  return .lcp
        case .auth:                 return .auth
        case .ipcp:                 return .ipcp
        case .callConnected, .echo: return .finalizing
        case .deadline:             return nil
        }
    }
}

// MARK: - 死活の表示語彙

public enum LivenessBadge: String, Sendable, Equatable, CaseIterable {
    /// サンプルがまだ無い。**警告色を出してはいけない**（起動直後を故障に見せない）。
    case unknown      = "確認中"
    case alive        = "応答あり"
    case noResponse   = "応答が途絶えています"
    /// D10 の fail-open。死ではない。「切れた」ではなく「確認できない」と言う。
    case unverifiable = "死活を確認できません"
}

// MARK: - エラー分類（PLAN §8）

public enum TunnelUIError: Sendable, Equatable {
    case offline
    case cannotReachServer(detail: String)
    case cannotVerifyServer
    case serverAcceptedButNoSession
    case serverRefused(detail: String)
    case credentialsRejected
    case accountRejected(detail: String)
    case serverWantsWeakerAuth(method: String)
    case negotiationFailed(stage: String)
    case reconnectGaveUp
    case configurationBlocked
    case autoConnectPaused
    case unexpected(detail: String)

    /// 安定コード。サポート問い合わせで人が読み上げる識別子なので、文言を変えても動かさない。
    public var code: String {
        switch self {
        case .offline:                    return "SSTP-101"
        case .cannotReachServer:          return "SSTP-102"
        case .cannotVerifyServer:         return "SSTP-103"
        case .serverAcceptedButNoSession: return "SSTP-201"
        case .serverRefused:              return "SSTP-202"
        case .credentialsRejected:        return "SSTP-301"
        case .accountRejected:            return "SSTP-302"
        case .serverWantsWeakerAuth:      return "SSTP-303"
        case .negotiationFailed:          return "SSTP-401"
        case .reconnectGaveUp:            return "SSTP-501"
        case .configurationBlocked:       return "SSTP-601"
        case .autoConnectPaused:          return "SSTP-602"
        case .unexpected:                 return "SSTP-999"
        }
    }

    /// 何が起きたかと、次に何をすればよいか。謝罪もぼかしも書かない。
    public var message: String {
        switch self {
        case .offline:
            return "インターネットに接続されていません。ネットワークを確認してください。"
        case .cannotReachServer(let d):
            return "サーバに到達できません（\(d)）。ホスト名とポート 443 を確認してください。"
        case .cannotVerifyServer:
            return "サーバの証明書を検証できませんでした。接続を中止しました。"
        case .serverAcceptedButNoSession:
            return "サーバは TLS を受け付けましたが SSTP セッションを開けませんでした。サーバ側で SSTP が有効か確認してください。"
        case .serverRefused(let d):
            return "サーバが接続を拒否しました（\(d)）。"
        case .credentialsRejected:
            return "ユーザー名またはパスワードが違います。"
        case .accountRejected(let d):
            return "アカウントが拒否されました（\(d)）。サーバ側の設定を確認してください。"
        case .serverWantsWeakerAuth(let m):
            return "サーバは \(m) しか受け付けません。平文の送信に同意しない限り接続しません。"
        case .negotiationFailed(let s):
            return "接続条件の交渉に失敗しました（\(s)）。"
        case .reconnectGaveUp:
            return "再接続をあきらめました。手動で接続し直してください。"
        case .configurationBlocked:
            return "macOS が VPN 構成の追加を許可しませんでした。"
        case .autoConnectPaused:
            return "接続の失敗が続いたため、自動接続を停止しました。"
        case .unexpected(let d):
            return "予期しない停止（\(d)）。"
        }
    }
}

// MARK: - 状態（11 case）

public enum TunnelUIState: Sendable, Equatable {
    /// 構成の読み込み中。**`off` を先に描いてしまわないため**に存在する段。
    case loading
    case notConfigured
    case configBlocked(reason: String)
    case off
    /// 切断中だが on-demand 待機（NE 経路のみ）。
    case armed
    case connecting(stage: ConnectingStage)
    /// ★セッション確立。`routed == false` ならシステムのトラフィックは通っていない。
    /// ★`since` は意図的に持たない。以前は `establishedAtWall ?? Date()` で埋めていたが、
    /// それは **reducer が内部で `Date()` を呼ぶ**ことを意味し、同じ `(snapshot, now)` でも
    /// state の等価性が壊れる（U1 レーンの実測: nil 経路で 1000 ペア中 110 ペアが非等価）。
    /// SwiftUI が等価性で差分を取ると無駄な再描画が回り続ける。表示にも使っていない。
    /// 「いつから接続中か」が要るなら `TunnelSnapshot.establishedAtWall` を直接読むこと。
    case sessionEstablished(address: String, dns: [String],
                            liveness: LivenessBadge, routed: Bool)
    case reconnecting(attempt: Int, of: Int)
    case disconnecting
    case autoConnectDisabledByLoopGuard
    case failed(TunnelUIError)

    /// NE 無しのビルドで到達しうるか。到達しない状態を UI に出すのは嘘なので、
    /// 表示可能集合をここで宣言し、テストで固定する。
    public var reachableWithoutNetworkExtension: Bool {
        switch self {
        case .loading, .notConfigured, .off, .connecting, .sessionEstablished,
             .disconnecting, .failed:
            // notConfigured は「接続先が未登録」というアプリ層の状態で、NE の有無とは
            // 無関係に到達する（U1 レーンの指摘。当初 false にしていたのは私の誤り）。
            return true
        case .configBlocked, .armed, .reconnecting,
             .autoConnectDisabledByLoopGuard:
            return false
        }
    }
}

// MARK: - スナップショット（D9: 絶対時刻のみを運ぶ）

/// セッション側が測り、UI 側が読む。**事前計算した経過時間を入れてはならない**
/// （キャッシュされた snapshot の経過時間は永遠に同じ値で、状態が進まなくなる）。
public struct TunnelSnapshot: Sendable, Equatable {

    public enum Phase: Sendable, Equatable {
        case loading
        case idle
        case connecting(ConnectingStage)
        case established
        case disconnecting
        case failed
    }

    public var phase: Phase
    public var address: String?
    public var dns: [String]
    /// 表示用の壁時計（「〜から接続中」）。判定には使わない。
    public var establishedAtWall: Date?
    public var liveness: LivenessSample
    public var lastError: TunnelUIError?
    /// システムのトラフィックがトンネルを通っているか。NE が無いビルドでは常に false。
    public var routed: Bool

    public init(phase: Phase = .loading,
                address: String? = nil,
                dns: [String] = [],
                establishedAtWall: Date? = nil,
                liveness: LivenessSample = LivenessSample(),
                lastError: TunnelUIError? = nil,
                routed: Bool = false) {
        self.phase = phase
        self.address = address
        self.dns = dns
        self.establishedAtWall = establishedAtWall
        self.liveness = liveness
        self.lastError = lastError
        self.routed = routed
    }
}

// MARK: - reducer（純関数）

public enum TunnelUIReducer {

    /// **純関数** f(snapshot, now)。`now` を進めるだけで死活の判定が変わることが、
    /// 事前計算した経過時間を運んでいないことの証拠になる。
    public static func state(from s: TunnelSnapshot,
                            now: ContinuousClock.Instant) -> TunnelUIState {
        switch s.phase {
        case .loading:               return .loading
        case .idle:                  return .off
        case .connecting(let stage): return .connecting(stage: stage)
        case .disconnecting:         return .disconnecting
        case .failed:
            return .failed(s.lastError ?? .unexpected(detail: "理由が記録されていません"))
        case .established:
            let badge: LivenessBadge
            switch Liveness.verdict(s.liveness, now: now) {
            case .unknown:      badge = .unknown
            case .alive:        badge = .alive
            case .noResponse:   badge = .noResponse
            case .unverifiable: badge = .unverifiable
            case .dead:
                // 主オラクル（LCP Echo）が死を宣告した。接続済みとして描かない。
                return .failed(.reconnectGaveUp)
            }
            // Date() を呼ばない ⇒ reducer は (snapshot, now) の純関数のまま。
            return .sessionEstablished(address: s.address ?? "-",
                                       dns: s.dns,
                                       liveness: badge,
                                       routed: s.routed)
        }
    }
}

// MARK: - 表示語彙（コピーデッキ）

public struct TunnelPresentation: Sendable, Equatable {
    /// メニューバーとウインドウ見出しの一行。
    public let title: String
    /// 詳細行（空でもよい）。
    public let detail: String
    /// SF Symbols 名。状態ごとに**単射**（アイコンが状態を偽らない）。
    public let symbol: String
    public let actionTitle: String
    /// **解除条件を取りこぼす状態で disabled にしない**。無効なのは必ず抜ける過渡状態だけ。
    public let actionEnabled: Bool
    /// 警告色を出すか。`unknown` では false（起動直後を故障に見せない）。
    public let warns: Bool

    public init(title: String, detail: String, symbol: String,
                actionTitle: String, actionEnabled: Bool, warns: Bool) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.actionTitle = actionTitle
        self.actionEnabled = actionEnabled
        self.warns = warns
    }
}

public enum TunnelCopy {

    /// routed == false のときタイトルに必ず含まれる印。テストがこの文字列で嘘を検出する。
    public static let unroutedMarker = "未ルーティング"

    /// routed == false のときの説明。トンネルが「ある」ことと「使われている」ことの差を書く。
    ///
    /// ★ 2026-08-29 に文言を訂正した。以前は「経路を張るには NetworkExtension が
    ///   必要です」と書いていたが、**NetworkExtension は既に入って動いている**。
    ///   routed == false の実際の理由は**経路の設定**（既定は VPN 内部レンジのみ）。
    ///   原因を別のものに帰する文言は、利用者を間違った対処へ誘導する。
    public static let unroutedExplanation =
        "SSTP セッションは確立しています。ただし現在の経路設定では、"
        + "この Mac の通常の通信はトンネルを通りません（経路を「すべて」にすると通ります）。"

    public static func present(_ state: TunnelUIState) -> TunnelPresentation {
        switch state {
        case .loading:
            return .init(title: "読み込み中", detail: "",
                         symbol: "hourglass",
                         actionTitle: "接続", actionEnabled: false, warns: false)

        case .notConfigured:
            return .init(title: "未設定", detail: "接続先を登録すると接続できます。",
                         symbol: "plus.circle",
                         actionTitle: "セットアップ", actionEnabled: true, warns: false)

        case .configBlocked(let reason):
            return .init(title: "構成が拒否されました", detail: reason,
                         symbol: "hand.raised.slash",
                         actionTitle: "やり直す", actionEnabled: true, warns: true)

        case .off:
            return .init(title: "未接続", detail: "",
                         symbol: "lock.open",
                         actionTitle: "接続", actionEnabled: true, warns: false)

        case .armed:
            return .init(title: "待機中", detail: "必要になったら自動で接続します。",
                         symbol: "bolt.badge.clock",
                         actionTitle: "接続", actionEnabled: true, warns: false)

        case .connecting(let stage):
            return .init(title: "接続中", detail: stage.label,
                         symbol: "arrow.triangle.2.circlepath",
                         actionTitle: "中止", actionEnabled: true, warns: false)

        case .sessionEstablished(let address, let dns, let liveness, let routed):
            var detail = "アドレス \(address)"
            if !dns.isEmpty { detail += " / DNS \(dns.joined(separator: ", "))" }
            detail += " / \(liveness.rawValue)"
            if !routed { detail += "\n" + unroutedExplanation }
            return .init(
                title: routed ? "接続済み" : "セッション確立（\(unroutedMarker)）",
                detail: detail,
                // routed の真偽でアイコンも変える。同じ錠アイコンで両方を描いたら嘘になる。
                symbol: routed ? "lock.fill" : "lock.trianglebadge.exclamationmark",
                actionTitle: "切断", actionEnabled: true,
                // 応答途絶は警告。未ルーティングも警告（動く VPN と誤認させない）。
                // unknown / unverifiable は警告にしない。
                warns: liveness == .noResponse || !routed)

        case .reconnecting(let attempt, let total):
            return .init(title: "再接続中", detail: "\(attempt) 回目 / 最大 \(total) 回",
                         symbol: "arrow.clockwise.circle",
                         actionTitle: "中止", actionEnabled: true, warns: false)

        case .disconnecting:
            return .init(title: "切断中", detail: "",
                         symbol: "stop.circle",
                         actionTitle: "切断中…", actionEnabled: false, warns: false)

        case .autoConnectDisabledByLoopGuard:
            return .init(title: "自動接続を停止しました",
                         detail: TunnelUIError.autoConnectPaused.message,
                         symbol: "exclamationmark.octagon",
                         actionTitle: "自動接続を再開", actionEnabled: true, warns: true)

        case .failed(let error):
            return .init(title: "接続できませんでした",
                         detail: "\(error.message)（\(error.code)）",
                         symbol: "xmark.octagon",
                         actionTitle: "再接続", actionEnabled: true, warns: true)
        }
    }
}
