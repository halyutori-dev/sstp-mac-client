// SSTPSampleApp.swift — SSTP SDK の iOS サンプル。
//
// 構成（非秘密）は UserDefaults、パスワードは SDK 経由で Data Protection Keychain に保存する。
// 識別子は Info.plist（ビルド設定から展開）から読み、ソースには書かない。
// 認証情報の初期値は持たない（利用者が入力する）。

import Combine
import Network
import SSTPKit
import SwiftUI

@main
struct SSTPSampleApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

enum SampleEnvironment {
    static func make() throws -> SSTPEnvironment {
        // appex の provider と同じキー名（KeychainScope.info*Key）を Info.plist から読む。
        try SSTPEnvironment(infoDictionary: Bundle.main.infoDictionary, localizedDescription: "SSTP Sample")
    }
}

/// 画面の入力値（非秘密）。UserDefaults に保存する。
struct SampleForm: Codable, Equatable {
    var id = UUID()
    var displayName = "SSTP Sample"
    var host = ""
    var port = "443"
    var serverName = ""
    var username = ""
    var useCustomRoutes = false
    var includedRoutes = ""
    var matchDomains = ""
    var probeHost = ""
    var probePort = "53"
    var resolveName = ""

    static let key = "sample.form.v1"

    init() {}

    /// 項目を足しても以前の保存値を読めるよう、全項目を省略可能として読む。
    /// ★ 特に `id` を失うと、新しい構成として保存され（設定アプリに構成が重複し）、
    ///   保存済みのパスワードとも結び付かなくなる。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SampleForm()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? d.id
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? d.displayName
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? d.host
        port = try c.decodeIfPresent(String.self, forKey: .port) ?? d.port
        serverName = try c.decodeIfPresent(String.self, forKey: .serverName) ?? d.serverName
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? d.username
        useCustomRoutes = try c.decodeIfPresent(Bool.self, forKey: .useCustomRoutes) ?? d.useCustomRoutes
        includedRoutes = try c.decodeIfPresent(String.self, forKey: .includedRoutes) ?? d.includedRoutes
        matchDomains = try c.decodeIfPresent(String.self, forKey: .matchDomains) ?? d.matchDomains
        probeHost = try c.decodeIfPresent(String.self, forKey: .probeHost) ?? d.probeHost
        probePort = try c.decodeIfPresent(String.self, forKey: .probePort) ?? d.probePort
        resolveName = try c.decodeIfPresent(String.self, forKey: .resolveName) ?? d.resolveName
    }

    static func load() -> SampleForm {
        guard let data = UserDefaults.standard.data(forKey: key),
              let form = try? JSONDecoder().decode(SampleForm.self, from: data) else { return SampleForm() }
        return form
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    private static func list(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " }).map(String.init)
    }

    func configuration() -> SSTPConfiguration {
        let domains = Self.list(matchDomains)
        return SSTPConfiguration(
            id: id, displayName: displayName, host: host, port: Int(port) ?? -1,
            serverName: serverName.isEmpty ? nil : serverName, username: username,
            routing: useCustomRoutes ? .custom(included: Self.list(includedRoutes), excluded: []) : .assignedSubnet,
            dns: useCustomRoutes && !domains.isEmpty ? .init(matchDomains: domains) : nil)
    }
}

@MainActor
final class SampleModel: ObservableObject {
    @Published var form = SampleForm.load()
    @Published var password = ""
    @Published var message = ""
    @Published var hasPassword = false
    @Published var probeResult = ""

    let manager: SSTPVPNManager?
    private var statusSubscription: AnyCancellable?
    /// 状態の移り変わりから接続の結果（完了・失敗・再接続中・切断）を作る（SDK）。
    private var watcher = SSTPConnectionWatcher()
    /// 接続要求の時間切れと、失敗理由の読み出し。新しい操作・結果で取り消す（古い結果で画面を上書きしない）。
    private var timeoutTask: Task<Void, Never>?
    private var reasonTask: Task<Void, Never>?

    private func cancelPendingTasks() {
        timeoutTask?.cancel(); timeoutTask = nil
        reasonTask?.cancel(); reasonTask = nil
    }

    init() {
        do {
            manager = SSTPVPNManager(environment: try SampleEnvironment.make())
        } catch {
            manager = nil
            message = "環境設定が不正です（Info.plist）: \(error)"
        }
        // SDK の状態（NEVPNStatusDidChange で更新）を画面へ流す。
        // ★ @Published の sink は値が変わる「前」に呼ばれるので、渡された新しい値を使う。
        statusSubscription = manager?.$statuses.sink { [weak self] statuses in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.objectWillChange.send()
                if let event = self.watcher.observe(statuses[self.form.id] ?? .invalid) {
                    self.show(event)
                }
            }
        }
        Task { await refresh() }
    }

    var status: SSTPStatus { manager?.status(for: form.id) ?? .invalid }

    func refresh() async {
        guard let manager else { return }
        do {
            try await manager.refresh()
            hasPassword = try manager.credentials.hasPassword(for: form.id)
        } catch {
            message = "状態の取得に失敗: \(error)"
        }
        objectWillChange.send()
    }

    func save() async {
        guard let manager else { return }
        // 保存では接続要求の時間切れを残す（待っている要求の失敗を見逃さない）。理由の読み出しだけ取り消す。
        reasonTask?.cancel(); reasonTask = nil
        form.save()
        let configuration = form.configuration()
        do {
            try configuration.validate()
            if !password.isEmpty {
                var secret = Array(password.utf8)
                password = ""
                try manager.credentials.setPassword(&secret, for: configuration)
            }
            try await manager.save(configuration)
            message = "保存しました"
        } catch {
            message = "保存できません: \(error)"
        }
        await refresh()
    }

    func connect() async {
        guard let manager else { return }
        cancelPendingTasks()
        let request = watcher.connectRequested()
        do {
            try await manager.connect(form.id)
            message = "接続しています…"
            // 途中の状態（connecting）を一度も見ないまま拒否された場合に備えて、時間切れで結果を出す。
            // 時間切れはこの要求（request）にだけ効く。
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self,
                      let event = self.watcher.timeoutElapsed(for: request) else { return }
                self.show(event)
            }
        } catch {
            watcher.disconnectRequested()
            message = "接続できません: \(error)"
        }
    }

    func disconnect() async {
        cancelPendingTasks()
        watcher.disconnectRequested()
        await manager?.disconnect(form.id)
        message = "切断しました"
    }

    /// 接続の結果を画面に出す。失敗と切断は、拡張が残した理由（code・stage）を読んで添える。
    private func show(_ event: SSTPConnectionWatcher.Event) {
        cancelPendingTasks()
        switch event {
        case .connected:
            message = "接続が完了しました"
        case .reconnecting:
            message = "回線が切れたため、再接続しています…"
        case .failed, .dropped:
            let head = event == .failed ? "接続できませんでした" : "接続が切れました"
            message = head
            reasonTask = Task { @MainActor [weak self] in
                // 切断理由は disconnected の直後に OS へ届くことがあるので、少し待ってから読む。
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                let reason = await self.lastErrorText()
                // 待っている間に別の操作・結果で画面が変わっていたら上書きしない。
                guard !Task.isCancelled, self.message == head else { return }
                self.message = "\(head)\n\(reason)"
            }
        }
    }

    private func lastErrorText() async -> String {
        guard let manager,
              let error = await manager.lastDisconnectError(for: form.id) as NSError? else {
            return "理由はまだ届いていません（「直近の切断理由」で確認できます）"
        }
        // 段の名前（stage）と MS-CHAPv2 の番号は SDK が載せる非秘密の値。
        let stage = error.userInfo["stage"] as? String ?? "-"
        let chap = (error.userInfo["msChapError"] as? Int).map(String.init) ?? "-"
        let detail = error.userInfo["detail"] as? String ?? "-"
        return "\(error.localizedDescription)\ncode=\(error.code) stage=\(stage) msChap=\(chap) detail=\(detail)"
    }

    func showLastError() async {
        message = "直近の切断理由: \(await lastErrorText())"
    }

    /// OS のリゾルバ（getaddrinfo）で名前を引く。Split DNS の確認用: matchDomains に入れた
    /// ドメインはトンネルの DNS へ、それ以外は通常の DNS へ問い合わせられる。
    func resolveWithSystem() async {
        form.save()
        let name = form.resolveName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { probeResult = "名前を入れてください"; return }
        probeResult = "名前解決中…"
        let started = Date()
        let result: String = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
                                     ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
                var head: UnsafeMutablePointer<addrinfo>?
                let rc = getaddrinfo(name, nil, &hints, &head)
                defer { if let head { freeaddrinfo(head) } }
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                guard rc == 0 else {
                    continuation.resume(returning: "失敗（\(ms) ms）: \(String(cString: gai_strerror(rc)))")
                    return
                }
                var addresses: [String] = []
                var cursor = head
                while let ai = cursor {
                    if let sa = ai.pointee.ai_addr, ai.pointee.ai_family == AF_INET {
                        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                            var addr = sin.pointee.sin_addr
                            _ = inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
                        }
                        let text = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                                          as: UTF8.self)
                        if !addresses.contains(text) { addresses.append(text) }
                    }
                    cursor = ai.pointee.ai_next
                }
                continuation.resume(returning: "\(name) → \(addresses.joined(separator: ", "))（\(ms) ms）")
            }
        }
        probeResult = result
    }

    /// トンネル内の DNS サーバへ UDP で問い合わせ、応答が返るかを確かめる（データプレーンの往復）。
    func probeDNS() async {
        form.save()
        guard !form.probeHost.isEmpty else { probeResult = "宛先 IP を入れてください"; return }
        probeResult = "DNS 問い合わせ中…"
        let id = UInt16.random(in: 1...UInt16.max)
        let started = Date()
        let connection = NWConnection(host: NWEndpoint.Host(form.probeHost), port: 53, using: .udp)
        let result: String = await withCheckedContinuation { continuation in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: DNSProbe.query(id: id, name: "www.apple.com"),
                                    completion: .contentProcessed { _ in })
                    connection.receiveMessage { data, _, _, error in
                        DispatchQueue.main.async {
                            guard once.claim() else { return }
                            if let data, let r = DNSProbe.parse(data, id: id) {
                                let ms = Int(Date().timeIntervalSince(started) * 1000)
                                continuation.resume(returning: "DNS 応答あり（\(ms) ms, rcode=\(r.rcode), answers=\(r.answers)）")
                            } else {
                                continuation.resume(returning: "応答を解釈できない: \(error.map { "\($0)" } ?? "不正な応答")")
                            }
                        }
                    }
                case .failed(let error):
                    if once.claim() { continuation.resume(returning: "失敗: \(error)") }
                default: break
                }
            }
            connection.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                if once.claim() { continuation.resume(returning: "タイムアウト（5 秒・応答なし）") }
            }
        }
        connection.cancel()
        probeResult = result
    }

    /// トンネル内の宛先へ TCP で接続できるかを確かめる（データプレーンの疎通確認）。
    func probe() async {
        form.save()
        guard let port = NWEndpoint.Port(form.probePort), !form.probeHost.isEmpty else {
            probeResult = "宛先とポートを入れてください"
            return
        }
        probeResult = "確認中…"
        let started = Date()
        let connection = NWConnection(host: NWEndpoint.Host(form.probeHost), port: port, using: .tcp)
        let result: String = await withCheckedContinuation { continuation in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume(returning: "TCP 接続成功（\(Int(Date().timeIntervalSince(started) * 1000)) ms）") }
                case .failed(let error), .waiting(let error):
                    if once.claim() { continuation.resume(returning: "失敗: \(error)") }
                default: break
                }
            }
            connection.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if once.claim() { continuation.resume(returning: "タイムアウト（8 秒）") }
            }
        }
        connection.cancel()
        probeResult = result
    }
}

/// DNS（UDP 53）の問い合わせを 1 回送り、応答の RCODE と回答数を返す（トンネル内の往復の確認）。
enum DNSProbe {
    /// `name` の A レコードを問う最小のクエリ（RFC 1035 §4.1）。
    static func query(id: UInt16, name: String) -> Data {
        var d = Data([UInt8(id >> 8), UInt8(id & 0xff), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0])
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8.prefix(63))
            d.append(UInt8(bytes.count)); d.append(contentsOf: bytes)
        }
        d.append(contentsOf: [0, 0, 1, 0, 1])
        return d
    }

    /// 応答の ID が一致すれば (rcode, 回答数)。
    static func parse(_ data: Data, id: UInt16) -> (rcode: Int, answers: Int)? {
        let b = [UInt8](data)
        guard b.count >= 12, UInt16(b[0]) << 8 | UInt16(b[1]) == id, b[2] & 0x80 != 0 else { return nil }
        return (Int(b[3] & 0x0f), Int(b[6]) << 8 | Int(b[7]))
    }
}

/// continuation を 1 度だけ resume するための印（main queue からだけ触る）。
final class OnceFlag: @unchecked Sendable {
    private var done = false
    func claim() -> Bool {
        if done { return false }
        done = true
        return true
    }
}

/// ホスト名・ユーザー名・CIDR などの ASCII だけの欄（IME の変換・自動大文字化・自動修正を切る）。
extension View {
    func asciiField() -> some View {
        self.keyboardType(.asciiCapable)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }
}

struct ContentView: View {
    @StateObject private var model = SampleModel()

    var body: some View {
        NavigationStack {
            Form {
                Section("接続先") {
                    TextField("ホスト（例: xxx.vpnazure.net）", text: $model.form.host)
                        .asciiField()
                    TextField("ポート", text: $model.form.port).keyboardType(.numberPad)
                    TextField("SNI（空ならホスト）", text: $model.form.serverName)
                        .asciiField()
                }
                Section("認証") {
                    TextField("ユーザー名", text: $model.form.username)
                        .asciiField()
                    SecureField(model.hasPassword ? "パスワード（保存済み。変更時のみ入力）" : "パスワード",
                                text: $model.password)
                }
                Section("経路") {
                    Toggle("宛先 CIDR を指定（Split Tunnel）", isOn: $model.form.useCustomRoutes)
                    if model.form.useCustomRoutes {
                        TextField("CIDR（カンマ区切り。例: 10.255.0.0/16）", text: $model.form.includedRoutes)
                            .asciiField()
                        TextField("Split DNS のドメイン（任意）", text: $model.form.matchDomains)
                            .asciiField()
                    } else {
                        Text("サーバが払い出したアドレスの /16 だけをトンネルへ").font(.footnote)
                    }
                }
                Section("操作") {
                    LabeledContent("状態", value: "\(model.status)")
                    Button("保存") { Task { await model.save() } }
                    Button("接続") { Task { await model.connect() } }
                        .disabled(model.status.isActive)
                    Button("切断") { Task { await model.disconnect() } }
                        .disabled(!model.status.isActive)
                    Button("直近の切断理由") { Task { await model.showLastError() } }
                    if !model.message.isEmpty { Text(model.message).font(.footnote) }
                }
                Section("疎通確認（トンネル内の宛先へ TCP）") {
                    TextField("宛先 IP（例: 10.255.170.254）", text: $model.form.probeHost)
                        .asciiField()
                    TextField("ポート", text: $model.form.probePort).keyboardType(.numberPad)
                    Button("TCP で確認") { Task { await model.probe() } }
                    Button("DNS（UDP 53）で確認") { Task { await model.probeDNS() } }
                    Text("TCP の Connection refused は、相手から拒否の応答が返った＝トンネル内を往復できた、という意味です").font(.footnote)
                    TextField("名前解決するホスト名（例: www.apple.com）", text: $model.form.resolveName)
                        .asciiField()
                    Button("名前解決（OS のリゾルバ）") { Task { await model.resolveWithSystem() } }
                    if !model.probeResult.isEmpty { Text(model.probeResult).font(.footnote) }
                }
            }
            .navigationTitle("SSTP Sample")
            .refreshable { await model.refresh() }
        }
    }
}
