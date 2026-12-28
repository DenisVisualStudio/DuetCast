import Foundation
import Network
import CryptoKit

/// 配对后的主通道：一条加密的 TCP 直连，音频和控制都走这里。
/// MCSession 只负责发现和配对：实测它持续传音频会偶发整条卡死。
/// 每帧 = 4 字节长度 + ChaChaPoly 密文；方向和序号参与校验，改动、重放、乱序都会断开
final class Pipe {
    private let key: SymmetricKey, server: Bool
    private let q = DispatchQueue(label: "duetcast.pipe", qos: .userInteractive)
    private var listener: NWListener?, connection: NWConnection?, trying: [NWConnection] = []
    private var sent: UInt64 = 0, seen: UInt64 = 0, pending = 0, done = false
    private let onUp: (Pipe) -> Void, onData: (Data) -> Void, onDown: (Pipe) -> Void
    static let limit = 70_000

    private init(_ key: SymmetricKey, server: Bool, up: @escaping (Pipe) -> Void, data: @escaping (Data) -> Void, down: @escaping (Pipe) -> Void) {
        self.key = key; self.server = server; onUp = up; onData = data; onDown = down
    }
    private static var tcp: NWParameters {
        let t = NWProtocolTCP.Options()
        t.noDelay = true; t.connectionTimeout = 5
        let p = NWParameters(tls: nil, tcp: t)
        p.serviceClass = .interactiveVoice
        return p
    }
    /// 音源方：开一个临时端口，准备好后回报端口号
    static func host(_ key: SymmetricKey, port: @escaping (UInt16) -> Void, up: @escaping (Pipe) -> Void, data: @escaping (Data) -> Void, down: @escaping (Pipe) -> Void) -> Pipe? {
        guard let l = try? NWListener(using: tcp) else { return nil }
        let p = Pipe(key, server: true, up: up, data: data, down: down)
        l.stateUpdateHandler = { [weak l] s in if case .ready = s, let n = l?.port?.rawValue { port(n) } }
        l.newConnectionHandler = { [weak p] c in
            guard let p, !p.done, p.connection == nil, p.trying.count < 8 else { c.cancel(); return }
            p.trying.append(c); p.open(c)
        }
        p.listener = l
        l.start(queue: p.q)
        return p
    }
    /// 收听方：每个地址都试，先通过校验的那条留下
    static func join(_ key: SymmetricKey, _ hosts: [String], _ port: UInt16, up: @escaping (Pipe) -> Void, data: @escaping (Data) -> Void, down: @escaping (Pipe) -> Void) -> Pipe? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let p = Pipe(key, server: false, up: up, data: data, down: down)
        p.q.async {
            p.trying = hosts.map { NWConnection(host: .init($0), port: port, using: tcp) }
            p.trying.forEach(p.open)
        }
        return p
    }
    private func open(_ c: NWConnection) {
        c.stateUpdateHandler = { [weak self, weak c] s in
            guard let self, let c else { return }
            switch s {
            case .ready:
                // 收听方先打招呼，音源方验过才认
                if !self.server, let hello = self.seal(Data("hello".utf8), 0) { c.send(content: hello, completion: .contentProcessed { _ in }) }
                self.read(c, first: true)
            case .failed, .cancelled: self.gone(c)
            default: break
            }
        }
        c.start(queue: q)
    }
    private func aad(_ fromServer: Bool, _ n: UInt64) -> Data { Data("\(fromServer ? "S" : "L")\(n)".utf8) }
    private func seal(_ d: Data, _ n: UInt64) -> Data? {
        guard let box = try? ChaChaPoly.seal(d, using: key, authenticating: aad(server, n)).combined else { return nil }
        var out = Data()
        withUnsafeBytes(of: UInt32(box.count).bigEndian) { out.append(contentsOf: $0) }
        return out + box
    }
    private func read(_ c: NWConnection, first: Bool) {
        // 连接还开着时由它自己留住 Pipe；close() 或断开后就放掉
        c.receive(minimumIncompleteLength: 4, maximumLength: 4) { head, _, _, _ in
            guard let head, head.count == 4 else { self.gone(c); return }
            let n = head.reduce(0) { $0 << 8 | Int($1) }
            guard n > 28, n <= (first ? 64 : Self.limit) else { self.gone(c); return }
            c.receive(minimumIncompleteLength: n, maximumLength: n) { body, _, _, _ in
                guard let body, body.count == n, let box = try? ChaChaPoly.SealedBox(combined: body),
                      let plain = try? ChaChaPoly.open(box, using: self.key, authenticating: self.aad(!self.server, first ? 0 : self.seen))
                else { self.gone(c); return }
                if first {
                    guard self.connection == nil, !self.done, plain == Data("hello".utf8) else { self.gone(c); return }
                    self.connection = c; self.seen = 1; self.sent = 1
                    if self.server, let hello = self.seal(Data("hello".utf8), 0) { c.send(content: hello, completion: .contentProcessed { _ in }) }
                    self.trying.filter { $0 !== c }.forEach { $0.cancel() }
                    self.trying = []; self.listener?.cancel(); self.listener = nil
                    self.onUp(self)
                } else { self.seen += 1; self.onData(plain) }
                self.read(c, first: false)
            }
        }
    }
    /// droppable：网络堵住时宁可丢掉旧声音，也不要越积越多
    func send(droppable: Bool = false, _ make: @escaping () -> Data) {
        q.async {
            guard let c = self.connection, !self.done, !droppable || self.pending < 300_000 else { return }
            guard let d = self.seal(make(), self.sent) else { return }
            self.sent += 1; self.pending += d.count
            c.send(content: d, completion: .contentProcessed { _ in self.pending -= d.count })
        }
    }
    private func gone(_ c: NWConnection) {
        c.stateUpdateHandler = nil; c.cancel()
        trying.removeAll { $0 === c }
        guard c === connection, !done else { return }
        connection = nil; done = true; onDown(self)
    }
    func close() {
        q.async {
            self.done = true; self.listener?.cancel(); self.listener = nil
            self.trying.forEach { $0.cancel() }; self.trying = []
            self.connection?.stateUpdateHandler = nil
            // 正常收尾：把已经排队的“停止”发完再关
            self.connection?.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [c = self.connection] _ in c?.cancel() })
            self.connection = nil
        }
    }
}
