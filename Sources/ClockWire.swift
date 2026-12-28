import Foundation
import CryptoKit

/// 音源方告诉收听方怎么直连。经已加密的 MCSession 发送，每次连接都换新密钥
struct Route: Codable {
    var key: Data, hosts: [String], tcp: UInt16, udp: UInt16
    static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?, out: [String] = []
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p, out.count < 16 {
            p = i.pointee.ifa_next
            guard let sa = i.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
                  i.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0, i.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &ip, &text, socklen_t(INET_ADDRSTRLEN)) != nil { out.append(String(cString: text)) }
        }
        return out
    }
}

/// 对时专用的 UDP 小通道。MCSession 里对时要排在音频后面，来回不对称，会差出几毫秒。
/// 每个包都加密校验，不认识的一律丢掉
final class ClockWire {
    private let fd: Int32, key: SymmetricKey, q = DispatchQueue(label: "duetcast.clock", qos: .userInteractive)
    private var reader: DispatchSourceRead?, timer: DispatchSourceTimer?
    private var targets: [sockaddr_in] = [], chosen = false
    private let sample: ((Double, Double) -> Void)?      // 往返、时钟差
    private static let ping = Data("duet-ping".utf8), pong = Data("duet-pong".utf8)

    /// 音源方：开端口等着回答
    init?(_ key: SymmetricKey) {
        guard let s = Self.open() else { return nil }
        fd = s; self.key = key; sample = nil
        listen()
    }
    /// 收听方：按收到的地址去问
    init?(_ key: SymmetricKey, _ hosts: [String], _ port: UInt16, sample: @escaping (Double, Double) -> Void) {
        guard let s = Self.open() else { return nil }
        fd = s; self.key = key; self.sample = sample
        for h in hosts {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            if inet_pton(AF_INET, h, &a.sin_addr) == 1 { targets.append(a) }
        }
        listen()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 0.1, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            for a in self.targets { self.send([now()], Self.ping, a) }
        }
        t.resume(); timer = t
    }
    var port: UInt16 {
        var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }
        return UInt16(bigEndian: a.sin_port)
    }
    private static func open() -> Int32? {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { return nil }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0, fcntl(s, F_SETFL, O_NONBLOCK) == 0 else { Darwin.close(s); return nil }
        var service = Int32(NET_SERVICE_TYPE_VO)      // 走低延迟队列
        setsockopt(s, SOL_SOCKET, SO_NET_SERVICE_TYPE, &service, 4)
        return s
    }
    private func send(_ values: [Double], _ tag: Data, _ to: sockaddr_in) {
        let plain = values.withUnsafeBytes { Data($0) }
        guard let box = try? ChaChaPoly.seal(plain, using: key, authenticating: tag).combined else { return }
        var a = to
        box.withUnsafeBytes { b in
            withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = sendto(fd, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
    }
    private func listen() {
        let fd = fd, r = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
        r.setEventHandler { [weak self] in self?.read() }
        r.setCancelHandler { Darwin.close(fd) }
        r.resume(); reader = r
    }
    private func read() {
        var bytes = [UInt8](repeating: 0, count: 256)
        while true {
            var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, bytes.count, 0, $0, &n) } }
            let t = now()
            guard c > 0 else { return }
            let asker = sample != nil
            guard let box = try? ChaChaPoly.SealedBox(combined: bytes[0..<c]),
                  let plain = try? ChaChaPoly.open(box, using: key, authenticating: asker ? Self.pong : Self.ping),
                  plain.count == (asker ? 24 : 8) else { continue }
            let v = plain.withUnsafeBytes { raw in (0..<plain.count / 8).map { raw.loadUnaligned(fromByteOffset: $0 * 8, as: Double.self) } }
            guard v.allSatisfy(\.isFinite) else { continue }
            if !asker { send([v[0], t, now()], Self.pong, a); continue }
            if !chosen { chosen = true; targets = [a] }      // 先答的那条路最快，以后只走它
            sample?((t - v[0]) - (v[2] - v[1]), ((v[0] - v[1]) + (t - v[2])) / 2)
        }
    }
    func close() { q.async { self.timer?.cancel(); self.reader?.cancel(); self.timer = nil; self.reader = nil } }
    deinit { timer?.cancel(); reader?.cancel() }
}
