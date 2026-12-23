import AppKit
import ServiceManagement

let args = CommandLine.arguments
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let port = UInt16(option("--port") ?? "") ?? 8765
let dataDir = option("--data").map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MeoRemote")
let webDir = option("--web").map { URL(fileURLWithPath: $0) } ?? Bundle.main.resourceURL!.appendingPathComponent("web")
let store = Store(dir: dataDir)
let hub = Hub(store: store, web: webDir)

// Đặt tài khoản từ Terminal: MeoRemote --set-login <tên>   (mật khẩu đọc từ stdin)
if let user = option("--set-login") {
    guard let pw = readLine(), pw.count >= Auth.minPassword else {
        print("Mật khẩu phải từ \(Auth.minPassword) ký tự"); exit(1)
    }
    do { try hub.server.queue.sync { try hub.auth.setLogin(username: user, password: pw) }; print("Đã lưu tài khoản"); exit(0) }
    catch { print("Lỗi: \(error.localizedDescription)"); exit(1) }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let tunnel = Tunnel(store: store, port: port)
    private var viewer: String?
    private var serverError: String?
    private var signals = [DispatchSourceSignal]()

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refreshIcon()

        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { NSApp.terminate(nil) }
            s.resume()
            signals.append(s)
        }

        hub.onViewerChange = { [weak self] ip in DispatchQueue.main.async { self?.viewer = ip; self?.refreshIcon() } }
        tunnel.onChange = { [weak self] in
            guard let self else { return }
            self.refreshIcon()
            print("Tunnel: \(self.tunnel.state)")
            fflush(stdout)
        }
        hub.server.start(port: port) { [weak self] err in
            DispatchQueue.main.async {
                if let err { self?.serverError = "Không mở được cổng \(port): \(err.localizedDescription)"; self?.refreshIcon(); return }
                print("MeoRemote: http://localhost:\(port)")
                fflush(stdout)
                self?.ready()
            }
        }
    }

    private func ready() {
        if !hub.auth.configured { editLogin() }
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if !InputInjector.allowed { InputInjector.requestAccess() }
        reportPermissions()
        startTunnelIfReady()
    }

    private var lastPermissions = ""
    /// Ghi ra log mỗi khi quyền thay đổi.
    private func reportPermissions() {
        let s = "Quyền: xem=\(CGPreflightScreenCaptureAccess()) điều khiển=\(InputInjector.allowed) post=\(CGPreflightPostEventAccess())"
        if s != lastPermissions { lastPermissions = s; print(s); fflush(stdout) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reportPermissions() }
    }

    /// Không bao giờ đưa máy lên Internet khi chưa đặt mật khẩu.
    private func startTunnelIfReady() {
        guard hub.auth.configured, !args.contains("--no-tunnel") else { return }
        tunnel.restart()
    }

    func applicationWillTerminate(_ n: Notification) { tunnel.stop() }

    private func refreshIcon() {
        let name = viewer != nil ? "eye.fill" : serverError != nil ? "exclamationmark.triangle" : "display"
        item.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "MeoRemote")
        item.button?.toolTip = viewer.map { "MeoRemote: đang được điều khiển từ \($0)" } ?? "MeoRemote"
    }

    private var publicURL: URL? { if case .up(let u) = tunnel.state { return u } else { return nil } }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        func add(_ title: String, _ sel: Selector? = nil) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self
            m.addItem(i)
        }
        if let serverError { add("⚠️ " + serverError) }
        if let viewer { add("Đang được điều khiển từ \(viewer)"); add("Ngắt người đang điều khiển", #selector(kick)); m.addItem(.separator()) }
        switch tunnel.state {
        case .off: add("Tunnel: đang tắt"); add("Bật tunnel", #selector(tunnelOn))
        case .missing: add("⚠️ Chưa cài cloudflared (chạy CHAY_REMOTE.command)")
        case .starting: add("Tunnel: đang kết nối…")
        case .verifying: add("Tunnel: đã nối, đang chờ Cloudflare kích hoạt link (có khi mất 10 phút)…"); add("Tắt tunnel", #selector(tunnelOff))
        case .dead(let u):
            add("⚠️ Cloudflare chưa kích hoạt link \(u.host ?? "")")
            add("Đang tự thử lại. Nên dùng tên miền riêng cho chắc.")
            add("Tắt tunnel", #selector(tunnelOff))
        case .retrying(let e): add("Tunnel lỗi, đang thử lại… \(e)")
        case .up(let u):
            add("Tunnel: đã kết nối")
            if let u { add(u.absoluteString, #selector(copyURL)); add("Chép link", #selector(copyURL)); add("Mở link", #selector(openURL)) }
            add("Tắt tunnel", #selector(tunnelOff))
        }
        m.addItem(.separator())
        if !CGPreflightScreenCaptureAccess() { add("⚠️ Cấp quyền Screen Recording…", #selector(openScreen)) }
        if !InputInjector.allowed { add("⚠️ Cấp quyền điều khiển chuột/phím…", #selector(openAX)) }
        add("Mở thử trên máy này", #selector(openLocal))
        add("Đổi tài khoản / mật khẩu…", #selector(editLogin))
        add("Dùng tên miền riêng…", #selector(editDomain))
        if Bundle.main.bundleIdentifier != nil {
            add("Tự chạy khi mở máy", #selector(toggleAuto))
            m.items.last?.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        m.addItem(.separator())
        add("Thoát", #selector(quit))
    }

    @objc private func kick() { hub.kickViewer(4001, "replaced") }
    @objc private func tunnelOn() { if hub.auth.configured { tunnel.start() } else { editLogin(); startTunnelIfReady() } }
    @objc private func tunnelOff() { tunnel.stop() }
    @objc private func openURL() { if let u = publicURL { NSWorkspace.shared.open(u) } }
    @objc private func openLocal() { NSWorkspace.shared.open(URL(string: "http://localhost:\(port)")!) }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func copyURL() {
        guard let u = publicURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(u.absoluteString, forType: .string)
    }
    @objc private func openScreen() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
    @objc private func openAX() { InputInjector.requestAccess(); NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) }

    @objc private func toggleAuto() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { alert("Không đổi được", error.localizedDescription) }
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    private func form(_ title: String, _ info: String, _ fields: [NSTextField]) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.addButton(withTitle: "Lưu")
        a.addButton(withTitle: "Huỷ")
        let stack = NSStackView(views: fields)
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: CGFloat(fields.count) * 32)
        fields.forEach { $0.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        for (i, f) in fields.enumerated() where i + 1 < fields.count { f.nextKeyView = fields[i + 1] }
        a.accessoryView = stack
        a.window.initialFirstResponder = fields.first
        return a.runModal() == .alertFirstButtonReturn
    }

    @objc private func editLogin() {
        let user = NSTextField(string: hub.auth.username), p1 = NSSecureTextField(), p2 = NSSecureTextField()
        user.placeholderString = "Tài khoản"
        p1.placeholderString = "Mật khẩu (từ \(Auth.minPassword) ký tự)"
        p2.placeholderString = "Nhập lại mật khẩu"
        var info = "Ai có tài khoản này là điều khiển được cả máy, nên đặt mật khẩu dài và không dùng lại ở nơi khác."
        while form("Tài khoản đăng nhập web", info, [user, p1, p2]) {
            let u = user.stringValue.trimmingCharacters(in: .whitespaces)
            if u.isEmpty { info = "Chưa nhập tài khoản."; continue }
            if p1.stringValue.count < Auth.minPassword { info = "Mật khẩu phải từ \(Auth.minPassword) ký tự."; continue }
            if p1.stringValue != p2.stringValue { info = "Hai lần nhập mật khẩu không giống nhau."; continue }
            do {
                try hub.server.queue.sync { try hub.auth.setLogin(username: u, password: p1.stringValue) }
                hub.kickViewer()
                if case .off = tunnel.state { startTunnelIfReady() }
            } catch { alert("Không lưu được", error.localizedDescription) }
            return
        }
    }

    @objc private func editDomain() {
        let url = NSTextField(string: store.config.publicURL ?? ""), token = NSSecureTextField(string: store.config.tunnelToken ?? "")
        url.placeholderString = "https://remote.tenmien.com"
        token.placeholderString = "Tunnel token"
        let info = "Cloudflare Zero Trust → Networks → Tunnels → tạo tunnel, thêm Public Hostname trỏ về http://localhost:\(port), rồi dán token vào đây. Để trống cả hai để quay lại link ngẫu nhiên miễn phí."
        guard form("Tên miền riêng", info, [url, token]) else { return }
        var u = url.stringValue.trimmingCharacters(in: .whitespaces)
        if !u.isEmpty, !u.hasPrefix("https://") { u = "https://" + u }
        let t = token.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try store.update { $0.publicURL = u.isEmpty ? nil : u; $0.tunnelToken = t.isEmpty ? nil : t }
            startTunnelIfReady()
        } catch { alert("Không lưu được", error.localizedDescription) }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate

// App không có cửa sổ vẫn cần menu Edit thì Cmd+V trong ô nhập mới chạy.
let mainMenu = NSMenu(), editItem = NSMenuItem(), edit = NSMenu(title: "Edit")
edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = edit
mainMenu.addItem(editItem)
app.mainMenu = mainMenu
app.run()
