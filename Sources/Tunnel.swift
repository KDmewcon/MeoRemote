import Foundation

/// Chạy và trông chừng tiến trình cloudflared. Dùng trên main thread.
final class Tunnel {
    enum State { case off, missing, starting, verifying, up(URL?), dead(URL), retrying(String) }

    private(set) var state = State.off { didSet { onChange?() } }
    var onChange: (() -> Void)?

    private let store: Store
    private let port: UInt16
    private var proc: Process?
    private var wanted = false
    private var backoff = 5.0
    private var quickURL: URL?
    private var lastError = ""
    private var pidFile: URL { store.dir.appendingPathComponent("cloudflared.pid") }

    init(store: Store, port: UInt16) { self.store = store; self.port = port }

    static func binary() -> String? {
        ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start() { wanted = true; backoff = 5; launch() }

    func restart() { stop(); start() }

    func stop() {
        wanted = false
        if let p = proc { proc = nil; p.terminationHandler = nil; p.terminate() }
        try? FileManager.default.removeItem(at: pidFile)
        state = .off
    }

    /// App bị tắt ngang thì cloudflared cũ có thể còn sống; dọn trước khi mở cái mới.
    private func killStale() {
        guard let s = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        var path = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).hasSuffix("/cloudflared") { kill(pid, SIGTERM) }
        try? FileManager.default.removeItem(at: pidFile)
    }

    private func launch() {
        guard wanted, proc == nil else { return }
        guard let bin = Self.binary() else {
            state = .missing
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.launch() }
            return
        }
        killStale()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        var env = ProcessInfo.processInfo.environment
        if let token = store.config.tunnelToken, !token.isEmpty {
            p.arguments = ["tunnel", "--no-autoupdate", "run"]
            env["TUNNEL_TOKEN"] = token // qua env để token không lộ trong `ps`
        } else {
            p.arguments = ["tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:\(port)"]
        }
        p.environment = env
        quickURL = nil
        lastError = ""
        let pipe = Pipe()
        p.standardError = pipe
        p.standardOutput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async { self?.read(s, from: p) }
        }
        p.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.died(p) } }
        do {
            state = .starting
            try p.run()
            proc = p
            try? "\(p.processIdentifier)".write(to: pidFile, atomically: true, encoding: .utf8)
        } catch {
            lastError = error.localizedDescription
            died(p)
        }
    }

    private func read(_ s: String, from p: Process) {
        guard p === proc else { return }
        for line in s.split(separator: "\n") {
            if let r = line.range(of: #"https://[a-z0-9-]+\.trycloudflare\.com"#, options: .regularExpression), !line[r].contains("//api.") {
                quickURL = URL(string: String(line[r]))
            }
            if line.contains(" ERR ") { lastError = String(line.drop { $0 != "E" }.prefix(140)) }
            if line.contains("Registered tunnel connection") {
                let named = store.config.tunnelToken?.isEmpty == false
                guard let url = named ? store.config.publicURL.flatMap(URL.init(string:)) : quickURL else { state = .up(nil); continue }
                if case .up = state { continue }
                if case .verifying = state { continue }
                state = .verifying
                // Link miễn phí có khi mất gần 10 phút mới sống, nên chờ đủ lâu rồi mới bỏ.
                verify(url, p, named: named, tries: named ? 20 : 300)
            }
        }
    }

    /// cloudflared báo "đã nối" chưa có nghĩa là link mở được: có lúc Cloudflare không tạo DNS cho link miễn phí.
    /// Hỏi qua DoH để máy không nhớ tạm kết quả "không tồn tại".
    static func resolves(_ host: String, done: @escaping (Bool) -> Void) {
        var c = URLComponents(string: "https://cloudflare-dns.com/dns-query")!
        c.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: "A")]
        var r = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        r.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: r) { d, _, _ in
            let o = d.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let ok = (o?["Answer"] as? [Any])?.isEmpty == false
            DispatchQueue.main.async { done(ok) }
        }.resume()
    }

    private func verify(_ url: URL, _ p: Process, named: Bool, tries: Int) {
        Self.resolves(url.host ?? "") { [weak self] ok in
            guard let self, self.wanted, p === self.proc else { return }
            if ok { self.backoff = 5; self.state = .up(url); return }
            if tries > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.verify(url, p, named: named, tries: tries - 1) }
                return
            }
            self.state = .dead(url)
            // Tên miền riêng: lỗi cấu hình, xin lại cũng vô ích nên chỉ kiểm tra tiếp. Link miễn phí: xin link mới.
            self.backoff = min(self.backoff * 2, 300)
            DispatchQueue.main.asyncAfter(deadline: .now() + self.backoff) {
                guard self.wanted, p === self.proc else { return }
                if named { self.verify(url, p, named: true, tries: 1) } else { p.terminate() }
            }
        }
    }

    private func died(_ p: Process) {
        if let cur = proc, cur !== p { return }
        proc = nil
        guard wanted else { return }
        state = .retrying(lastError)
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff) { [weak self] in self?.launch() }
        backoff = min(backoff * 2, 300)
    }
}
