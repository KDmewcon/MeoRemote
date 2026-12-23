import CryptoKit
import Foundation
import Network

struct Request {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    func cookie(_ name: String) -> String? {
        for part in (headers["cookie"] ?? "").split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == name { return kv[1] }
        }
        return nil
    }

    /// Cloudflare gắn IP thật của khách. Server chỉ nghe ở 127.0.0.1 nên header này chỉ đến từ tunnel.
    var clientIP: String { headers["cf-connecting-ip"] ?? "local" }
    var isHTTPS: Bool { headers["x-forwarded-proto"] == "https" }

    /// Chặn trang web khác lén gọi vào (CSRF / WebSocket hijack).
    var sameOrigin: Bool {
        guard let o = headers["origin"], let host = headers["host"], let u = URL(string: o), let h = u.host else { return false }
        let origin = u.port.map { "\(h):\($0)" } ?? h
        return origin.lowercased() == host.lowercased()
    }
}

/// HTTP/1.1 + WebSocket tối giản, chỉ nghe loopback. Mọi thứ chạy trên `queue`.
final class HTTPServer {
    let queue = DispatchQueue(label: "meoremote.net", qos: .userInteractive)
    var route: ((Request, Connection) -> Void)?
    private var listener: NWListener?
    private var connections = [ObjectIdentifier: Connection]()

    func start(port: UInt16, ready: @escaping (Error?) -> Void) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        do {
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { st in
                switch st {
                case .ready: ready(nil)
                case .failed(let e): ready(e)
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] c in
                guard let self, self.connections.count < 200 else { c.cancel(); return }
                let conn = Connection(c, server: self)
                self.connections[ObjectIdentifier(conn)] = conn
                conn.start()
            }
            l.start(queue: queue)
            listener = l
        } catch { ready(error) }
    }

    fileprivate func forget(_ c: Connection) { connections[ObjectIdentifier(c)] = nil }
}

final class Connection {
    private let c: NWConnection
    private unowned let server: HTTPServer
    private var buf = Data()
    private var busy = false
    private var closed = false
    private var lastActive = Date()
    private(set) var ws: WebSocket?

    init(_ c: NWConnection, server: HTTPServer) { self.c = c; self.server = server }

    func start() {
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        c.start(queue: server.queue)
        receive()
        watchIdle()
    }

    private func watchIdle() {
        server.queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, !self.closed, self.ws == nil else { return }
            if Date().timeIntervalSince(self.lastActive) > 60 { self.finish() } else { self.watchIdle() }
        }
    }

    func finish() {
        guard !closed else { return }
        closed = true
        c.cancel()
        ws?.didClose()
        ws = nil
        server.forget(self)
    }

    private func receive() {
        c.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, err in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.lastActive = Date()
                if let ws = self.ws { ws.feed(data) } else { self.buf.append(data); self.parse() }
            }
            if done || err != nil { self.finish() } else { self.receive() }
        }
    }

    private func parse() {
        guard !busy, ws == nil, !closed else { return }
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else {
            if buf.count > 32 * 1024 { finish() }
            return
        }
        guard let head = String(data: buf[buf.startIndex..<end.lowerBound], encoding: .utf8) else { finish(); return }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count == 3 else { finish(); return }
        var headers = [String: String]()
        for l in lines {
            guard let i = l.firstIndex(of: ":") else { continue }
            headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { respond(411, close: true); return }
        let len = Int(headers["content-length"] ?? "0") ?? -1
        guard len >= 0, len <= 8192 else { respond(413, close: true); return }
        guard buf.distance(from: end.upperBound, to: buf.endIndex) >= len else { return }
        let bodyEnd = buf.index(end.upperBound, offsetBy: len)
        let body = Data(buf[end.upperBound..<bodyEnd])
        buf = Data(buf[bodyEnd...])
        busy = true
        let path = String(first[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
        server.route?(Request(method: String(first[0]), path: path, headers: headers, body: body), self)
    }

    static let reasons = [200: "OK", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
                          404: "Not Found", 405: "Method Not Allowed", 411: "Length Required",
                          413: "Payload Too Large", 429: "Too Many Requests"]

    func respond(_ status: Int, type: String = "application/json", headers: [String: String] = [:], body: Data = Data(), close: Bool = false) {
        guard !closed else { return }
        var h = "HTTP/1.1 \(status) \(Self.reasons[status] ?? "OK")\r\n"
        var all = [
            "Content-Type": type,
            "Content-Length": "\(body.count)",
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
            "X-Frame-Options": "DENY",
            "Referrer-Policy": "no-referrer",
            "X-Robots-Tag": "noindex, nofollow",
            "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'",
            "Connection": close ? "close" : "keep-alive",
        ]
        all.merge(headers) { $1 }
        for (k, v) in all { h += "\(k): \(v)\r\n" }
        h += "\r\n"
        c.send(content: Data(h.utf8) + body, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            if close || err != nil { self.finish(); return }
            self.busy = false
            self.parse()
        })
    }

    func json(_ status: Int, _ obj: [String: Any], headers: [String: String] = [:]) {
        respond(status, headers: headers, body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data())
    }

    func upgrade(_ req: Request) -> WebSocket? {
        guard req.headers["upgrade"]?.lowercased() == "websocket", let key = req.headers["sec-websocket-key"] else {
            respond(400); return nil
        }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        c.send(content: Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8),
               completion: .idempotent)
        let w = WebSocket(self)
        ws = w
        if !buf.isEmpty { let rest = buf; buf = Data(); server.queue.async { w.feed(rest) } }
        return w
    }

    fileprivate func raw(_ d: Data, then: (() -> Void)? = nil) {
        guard !closed else { return }
        c.send(content: d, completion: .contentProcessed { _ in then?() })
    }
}

final class WebSocket {
    var onText: ((Data) -> Void)?
    var onClose: (() -> Void)?
    var onPong: (() -> Void)?
    private weak var conn: Connection?
    private var buf = [UInt8]()
    private var message = [UInt8]()
    private var messageOp: UInt8 = 0
    private var closing = false
    private static let maxMessage = 2 * 1024 * 1024

    init(_ c: Connection) { conn = c }

    func send(json: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: json) else { return }
        frame(1, d)
    }

    func send(binary d: Data) { frame(2, d) }

    func ping() { frame(9, Data()) }

    func close(_ code: UInt16, _ reason: String) {
        guard !closing else { return }
        frame(8, Data([UInt8(code >> 8), UInt8(code & 255)]) + Data(reason.utf8)) { [weak self] in self?.conn?.finish() }
        closing = true
    }

    private func frame(_ op: UInt8, _ d: Data, then: (() -> Void)? = nil) {
        guard !closing else { return }
        var h = Data([0x80 | op])
        switch d.count {
        case ..<126: h.append(UInt8(d.count))
        case ..<65536: h.append(126); h.append(UInt8(d.count >> 8)); h.append(UInt8(d.count & 255))
        default:
            h.append(127)
            for i in (0..<8).reversed() { h.append(UInt8((d.count >> (i * 8)) & 255)) }
        }
        conn?.raw(h + d, then: then)
    }

    fileprivate func didClose() { let f = onClose; onClose = nil; onText = nil; f?() }

    fileprivate func feed(_ d: Data) {
        buf.append(contentsOf: d)
        var i = 0
        while true {
            let left = buf.count - i
            guard left >= 2 else { break }
            let fin = buf[i] & 0x80 != 0, op = buf[i] & 0x0f
            guard buf[i + 1] & 0x80 != 0 else { conn?.finish(); return } // client bắt buộc phải mask
            var len = Int(buf[i + 1] & 0x7f), o = 2
            if len == 126 {
                guard left >= 4 else { break }
                len = Int(buf[i + 2]) << 8 | Int(buf[i + 3]); o = 4
            } else if len == 127 {
                guard left >= 10 else { break }
                guard buf[(i + 2)..<(i + 6)].allSatisfy({ $0 == 0 }) else { conn?.finish(); return }
                len = (0..<4).reduce(0) { $0 << 8 | Int(buf[i + 6 + $1]) }; o = 10
            }
            guard len + message.count <= Self.maxMessage else { close(1009, "too big"); return }
            guard left >= o + 4 + len else { break }
            let m = i + o, p = m + 4
            var payload = Array(buf[p..<(p + len)])
            for k in 0..<len { payload[k] ^= buf[m + (k & 3)] }
            i = p + len
            switch op {
            case 0, 1, 2:
                if op != 0 { messageOp = op; message.removeAll(keepingCapacity: true) }
                message.append(contentsOf: payload)
                if fin {
                    let done = message
                    message.removeAll(keepingCapacity: true)
                    if messageOp == 1 { onText?(Data(done)) }
                }
            case 8: close(1000, ""); return
            case 9: frame(10, Data(payload))
            case 10: onPong?()
            default: break
            }
            if closing { return }
        }
        if i > 0 { buf.removeFirst(i) }
    }
}
