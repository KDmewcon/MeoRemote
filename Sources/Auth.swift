import CommonCrypto
import CryptoKit
import Foundation

struct Config: Codable {
    var username: String?
    var salt: Data?
    var hash: Data?
    var iterations: Int?
    var tunnelToken: String?
    var publicURL: String?
}

final class Store {
    let dir: URL
    private(set) var config: Config
    private var file: URL { dir.appendingPathComponent("config.json") }

    init(dir: URL) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let f = dir.appendingPathComponent("config.json")
        config = (try? JSONDecoder().decode(Config.self, from: Data(contentsOf: f))) ?? Config()
    }

    func update(_ change: (inout Config) -> Void) throws {
        var c = config
        change(&c)
        let data = try JSONEncoder().encode(c)
        let tmp = dir.appendingPathComponent("config.tmp")
        try? FileManager.default.removeItem(at: tmp)
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(tmp.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        config = c
    }
}

func randomBytes(_ n: Int) -> Data {
    var d = Data(count: n)
    let r = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
    precondition(r == errSecSuccess)
    return d
}

/// Tài khoản, phiên đăng nhập và chống dò mật khẩu. Trạng thái chỉ đụng tới trên `queue` của server.
final class Auth {
    enum Result { case ok(token: String), wrong(left: Int), blocked(seconds: Int), busy }

    static let minPassword = 10
    static let sessionLife: TimeInterval = 12 * 3600
    private static let iterations = 600_000
    private static let maxFails = 5
    private static let blockTime: TimeInterval = 15 * 60

    private let store: Store
    private let queue: DispatchQueue
    private let work = DispatchQueue(label: "meoremote.auth")
    private var sessions = [Data: Date]()
    private var fails = [String: (count: Int, last: Date)]()
    private var queued = 0

    init(store: Store, queue: DispatchQueue) { self.store = store; self.queue = queue }

    var configured: Bool { store.config.hash != nil }
    var username: String { store.config.username ?? "" }

    private static func derive(_ password: String, salt: Data, iterations: Int) -> Data {
        let pw = Array(password.precomposedStringWithCanonicalMapping.utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { s in
            pw.withUnsafeBufferPointer { p in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), UnsafeRawPointer(p.baseAddress)?.assumingMemoryBound(to: CChar.self), pw.count,
                                     s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &out, out.count)
            }
        }
        precondition(status == kCCSuccess)
        return Data(out)
    }

    /// Đặt tài khoản mới và đăng xuất mọi nơi. Gọi trên `queue`.
    func setLogin(username: String, password: String) throws {
        let salt = randomBytes(16)
        let h = Self.derive(password, salt: salt, iterations: Self.iterations)
        try store.update { $0.username = username; $0.salt = salt; $0.hash = h; $0.iterations = Self.iterations }
        sessions.removeAll()
        fails.removeAll()
    }

    /// IPv6: gộp theo /64, vì một người có thể đổi thoải mái trong dải đó.
    private func bucket(_ ip: String) -> String {
        var a = in6_addr()
        guard ip.contains(":"), inet_pton(AF_INET6, ip, &a) == 1 else { return ip }
        return withUnsafeBytes(of: &a) { $0.prefix(8).map { String(format: "%02x", $0) }.joined() }
    }

    func login(username: String, password: String, ip: String, done: @escaping (Result) -> Void) {
        let key = bucket(ip), now = Date()
        fails = fails.filter { now.timeIntervalSince($0.value.last) < Self.blockTime }
        if let f = fails[key], f.count >= Self.maxFails {
            done(.blocked(seconds: Int(Self.blockTime - now.timeIntervalSince(f.last)) + 1)); return
        }
        guard queued < 8, password.utf8.count <= 1024, let salt = store.config.salt, let hash = store.config.hash,
              let it = store.config.iterations else { done(.busy); return }
        // Tính trước một lần sai: gửi dồn nhiều yêu cầu song song cũng không vượt được giới hạn.
        fails[key] = ((fails[key]?.count ?? 0) + 1, now)
        queued += 1
        let userOK = SHA256.hash(data: Data(username.utf8)) == SHA256.hash(data: Data(self.username.utf8))
        work.async {
            let got = Self.derive(password, salt: salt, iterations: it)
            let same = zip(got, hash).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0 && got.count == hash.count
            self.queue.async {
                self.queued -= 1
                guard same, userOK, self.store.config.hash == hash else {
                    done(.wrong(left: max(0, Self.maxFails - (self.fails[key]?.count ?? 0)))); return
                }
                self.fails[key] = nil
                let token = randomBytes(32).map { String(format: "%02x", $0) }.joined()
                self.sessions = self.sessions.filter { $0.value > Date() }
                self.sessions[self.digest(token)] = Date().addingTimeInterval(Self.sessionLife)
                done(.ok(token: token))
            }
        }
    }

    private func digest(_ t: String) -> Data { Data(SHA256.hash(data: Data(t.utf8))) }

    func valid(_ token: String?) -> Bool {
        guard let token, let exp = sessions[digest(token)] else { return false }
        return exp > Date()
    }

    func logout(_ token: String?) { if let token { sessions[digest(token)] = nil } }
}
