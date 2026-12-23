import AppKit
import CryptoKit
import IOKit.pwr_mgt

/// Nối web <-> máy: định tuyến HTTP và một phiên điều khiển duy nhất tại một thời điểm.
final class Hub {
    let server = HTTPServer()
    let auth: Auth
    var onViewerChange: ((String?) -> Void)?

    private let web: URL
    private let input = InputInjector()
    private var viewer: Viewer?

    init(store: Store, web: URL) {
        self.web = web
        auth = Auth(store: store, queue: server.queue)
        server.route = { [weak self] in self?.handle($0, $1) }
    }

    func kickViewer(_ code: UInt16 = 4003, _ why: String = "logout") {
        server.queue.async { self.viewer?.ws.close(code, why) }
    }

    private static let files: [String: (String, String)] = [
        "/": ("index.html", "text/html; charset=utf-8"),
        "/app.js": ("app.js", "text/javascript; charset=utf-8"),
        "/style.css": ("style.css", "text/css; charset=utf-8"),
        "/icon.svg": ("icon.svg", "image/svg+xml"),
        "/manifest.webmanifest": ("manifest.webmanifest", "application/manifest+json"),
    ]

    private func handle(_ req: Request, _ c: Connection) {
        let token = req.cookie("mr_session")
        switch (req.method, req.path) {
        case ("GET", "/api/me"):
            if auth.valid(token) { c.json(200, ["user": auth.username, "host": Host.current().localizedName ?? "Mac"]) }
            else { c.json(401, ["configured": auth.configured]) }

        case ("POST", "/api/login"):
            guard req.sameOrigin, req.headers["content-type"]?.hasPrefix("application/json") == true else { c.respond(403); return }
            guard let o = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                  let u = o["username"] as? String, let p = o["password"] as? String else { c.respond(400); return }
            auth.login(username: u, password: p, ip: req.clientIP) { r in
                switch r {
                case .ok(let t):
                    let secure = req.isHTTPS ? "; Secure" : ""
                    c.json(200, ["ok": true], headers: ["Set-Cookie": "mr_session=\(t); Path=/; HttpOnly; SameSite=Strict; Max-Age=\(Int(Auth.sessionLife))\(secure)"])
                case .wrong(let left): c.json(401, ["error": "wrong", "left": left])
                case .blocked(let s): c.json(429, ["error": "blocked", "seconds": s])
                case .busy: c.json(429, ["error": "busy"])
                }
            }

        case ("POST", "/api/logout"):
            guard req.sameOrigin else { c.respond(403); return }
            auth.logout(token)
            if let v = viewer, v.token == token { v.ws.close(4003, "logout") }
            c.json(200, ["ok": true], headers: ["Set-Cookie": "mr_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"])

        case ("GET", "/ws"):
            guard req.sameOrigin else { c.respond(403); return }
            guard auth.valid(token), let token else { c.respond(401); return }
            guard let ws = c.upgrade(req) else { return }
            viewer?.ws.close(4001, "replaced")
            let v = Viewer(ws: ws, token: token, input: input, queue: server.queue) { [weak self] in self?.auth.valid(token) ?? false }
            viewer = v
            onViewerChange?(req.clientIP)
            ws.onClose = { [weak self, weak v] in
                v?.shutdown()
                guard let self, let v, self.viewer === v else { return }
                self.viewer = nil
                self.onViewerChange?(nil)
            }
            v.begin()

        case ("GET", let path):
            guard let f = Self.files[path], let d = try? Data(contentsOf: web.appendingPathComponent(f.0)) else { c.respond(404); return }
            c.respond(200, type: f.1, body: d)

        default: c.respond(405)
        }
    }
}

/// Một người đang xem. Chạy trên queue của server.
final class Viewer {
    let ws: WebSocket
    let token: String
    private let input: InputInjector
    private let queue: DispatchQueue
    private let stillValid: () -> Bool
    private let streamer = Streamer()
    private var quality = Quality.all["balanced"]!
    private var display = CGMainDisplayID()
    private var timer: DispatchSourceTimer?
    private var assertion: IOPMAssertionID = 0
    private var alive = true
    private var started = false
    private var lastWarn = -100.0

    private var clipCount = NSPasteboard.general.changeCount
    private var cursorHash = Data()
    private var ticks = 0
    private var lastDisplays = ""
    private static let clipQueue = DispatchQueue(label: "meoremote.clipboard")

    init(ws: WebSocket, token: String, input: InputInjector, queue: DispatchQueue, stillValid: @escaping () -> Bool) {
        self.ws = ws; self.token = token; self.input = input; self.queue = queue; self.stillValid = stillValid
    }

    func begin() {
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("MeoRemote" as CFString, kIOPMUserActiveLocal, &id) // đánh thức màn hình
        IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "MeoRemote đang có người điều khiển" as CFString, &assertion)
        input.displayID = display
        streamer.onVideo = { [weak self] d in self?.queue.async { if self?.alive == true { self?.ws.send(binary: d) } } }
        streamer.onEvent = { [weak self] e in self?.queue.async { if self?.alive == true { self?.ws.send(json: e) } } }
        ws.onText = { [weak self] d in self?.message(d) }
        sendDisplays()
        warnIfBlocked()
        // Đo độ trễ khi đường còn trống, rồi mới phát hình.
        let t0 = CACurrentMediaTime()
        ws.onPong = { [weak self] in self?.startStream(rtt: CACurrentMediaTime() - t0) }
        ws.ping()
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.startStream(rtt: 0.3) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.05, repeating: 0.05)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func warnIfBlocked() {
        guard !InputInjector.allowed, CACurrentMediaTime() - lastWarn > 8 else { return }
        lastWarn = CACurrentMediaTime()
        ws.send(json: ["t": "warn", "m": "Máy Mac chưa cho MeoRemote điều khiển chuột/phím. Trên Mac: bấm biểu tượng MeoRemote → Cấp quyền điều khiển"])
    }

    private func startStream(rtt: Double) {
        guard alive, !started else { return }
        started = true
        streamer.start(display: display, quality: quality, rtt: rtt)
    }

    func shutdown() {
        guard alive else { return }
        alive = false
        timer?.cancel()
        streamer.stop()
        input.releaseAll()
        if assertion != 0 { IOPMAssertionRelease(assertion) }
    }

    // MARK: Máy -> web

    private func sendDisplays() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var n: UInt32 = 0
        CGGetActiveDisplayList(8, &ids, &n)
        let list = ids.prefix(Int(n)).map { id -> [String: Any] in
            let b = CGDisplayBounds(id)
            return ["id": Int(id), "w": Int(b.width), "h": Int(b.height), "main": CGDisplayIsMain(id) != 0]
        }
        let sig = list.map { "\($0["id"]!)-\($0["w"]!)x\($0["h"]!)" }.joined(separator: ",")
        guard sig != lastDisplays, !list.isEmpty else { return }
        let changed = !lastDisplays.isEmpty
        lastDisplays = sig
        if !list.contains(where: { $0["id"] as? Int == Int(display) }) { display = CGMainDisplayID() }
        input.displayID = display
        ws.send(json: ["t": "displays", "list": list, "current": Int(display)])
        if changed, started { streamer.start(display: display, quality: quality) }
    }

    private func tick() {
        ticks += 1
        sendCursor()
        if ticks % 10 == 0 { sendClipboard() }
        if ticks % 40 == 0 { sendDisplays() }
        if ticks % 200 == 0, !stillValid() { ws.close(4003, "expired") }
    }

    private func sendCursor() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let cur = NSCursor.currentSystem else { return }
            let img = cur.image, size = img.size, hot = cur.hotSpot
            guard size.width > 0, size.height > 0, size.width <= 256, size.height <= 256,
                  let one = Self.png(img, size, 1) else { return }
            let hash = Data(SHA256.hash(data: one + Data("\(hot)".utf8)))
            guard hash != self.cursorHash, let two = Self.png(img, size, 2) else { return }
            self.cursorHash = hash
            let msg: [String: Any] = ["t": "cursor", "x": hot.x, "y": hot.y, "w": size.width, "h": size.height,
                                      "p1": one.base64EncodedString(), "p2": two.base64EncodedString()]
            self.queue.async { if self.alive { self.ws.send(json: msg) } }
        }
    }

    private static func png(_ img: NSImage, _ size: NSSize, _ scale: CGFloat) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width) * scale), pixelsHigh: Int(ceil(size.height) * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: ceil(size.width), height: ceil(size.height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(origin: .zero, size: size))
        return rep.representation(using: .png, properties: [:])
    }

    private func sendClipboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != clipCount else { return }
        clipCount = pb.changeCount
        // Trình quản lý mật khẩu đánh dấu các mục này là bí mật: không gửi đi.
        let secret: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]
        if let types = pb.types, types.contains(where: { secret.contains($0.rawValue) }) { return }
        // macOS có thể hiện hộp thoại xin quyền và chặn lệnh đọc, nên đọc ở luồng riêng.
        Self.clipQueue.async { [weak self] in
            guard let s = pb.string(forType: .string), !s.isEmpty, s.utf8.count <= 1_000_000 else { return }
            self?.queue.async { if self?.alive == true { self?.ws.send(json: ["t": "clip", "s": s]) } }
        }
    }

    // MARK: Web -> máy

    private func message(_ d: Data) {
        guard alive, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let t = o["t"] as? String else { return }
        func num(_ k: String) -> Double { let v = (o[k] as? NSNumber)?.doubleValue ?? 0; return v.isFinite ? v : 0 }
        func int(_ k: String) -> Int { Int(min(max(num(k), -1e9), 1e9)) }
        func bool(_ k: String) -> Bool { o[k] as? Bool ?? false }
        if ["b", "k", "text", "paste", "combo"].contains(t) { warnIfBlocked() }
        switch t {
        case "a": streamer.ack(seq: UInt32(min(max(num("s"), 0), 4294967295)), decodeQueue: int("q"))
        case "m": input.move(num("x"), num("y"))
        case "b": input.button(int("b"), down: bool("d"), x: num("x"), y: num("y"), clicks: int("n"))
        case "w": input.scroll(dx: num("x"), dy: num("y"))
        case "k": if let c = o["c"] as? String { input.key(c, down: bool("d"), caps: bool("l")) }
        case "combo": if let k = o["k"] as? [String] { input.combo(k) }
        case "text": input.text(String((o["s"] as? String ?? "").prefix(5000)), backspaces: int("n"))
        case "paste":
            if let s = o["s"] as? String, !s.isEmpty {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(s, forType: .string)
                clipCount = pb.changeCount
            }
            input.combo(["MetaLeft", "KeyV"])
        case "release": input.releaseAll()
        case "mission":
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Mission Control.app"), configuration: .init())
        case "key": streamer.requestKeyframe()
        case "vis": streamer.setPaused(!bool("v"))
        case "ping": ws.send(json: ["t": "pong", "i": num("i")])
        case "quality":
            guard let q = Quality.all[o["id"] as? String ?? ""] else { return }
            quality = q
            if started { streamer.start(display: display, quality: q) }
        case "display":
            let id = CGDirectDisplayID(max(0, int("id")))
            guard CGDisplayIsActive(id) != 0 else { return }
            input.releaseAll()
            display = id
            input.displayID = id
            if started { streamer.start(display: id, quality: quality) }
        default: break
        }
    }
}
