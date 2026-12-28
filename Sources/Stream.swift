import MultipeerConnectivity
import CryptoKit

/// 消息类型。10–13 是 Transport 的播放控制
enum Kind {
    static let audio: UInt8 = 0      // 该播的时间、采样率 + PCM
    static let ping: UInt8 = 1, pong: UInt8 = 2
    static let ack: UInt8 = 3        // 1 = 收到有声样本，加上最小余量（秒）
    static let beat: UInt8 = 4       // 音源方带上当前缓冲（毫秒）
    static let score: UInt8 = 5      // 应答方 → 邀请方：活跃度
    static let source: UInt8 = 6     // 音源方 → 收听方：正在同步的 App
    static let role: UInt8 = 7       // 邀请方 → 应答方：1 = 你是音源
    static let bond: UInt8 = 8       // 重连用的密钥
    static let bye: UInt8 = 9        // 主动停止，不要重连
    static let delay: UInt8 = 14     // 两边共用的缓冲
    static let route: UInt8 = 16     // 音源方 → 收听方：直连用的密钥、端口、地址
    static let failed: UInt8 = 15    // 播放控制失败 + 原因
}
func packet(_ kind: UInt8, _ a: Double = 0, _ b: Double = 0) -> Data {
    var d = Data([kind])
    for var x in [a, b] { withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
    return d
}

/// 直连接通前的消息都从这里排队发出，一律可靠传输。
/// 实测：可靠和不可靠混着发、或几个线程同时发，MCSession 会偶发整条堵死
enum Wire {
    private static let q = DispatchQueue(label: "duetcast.wire", qos: .userInteractive)
    static func send(_ s: MCSession, _ make: @escaping () -> Data) {
        q.async { if let p = s.connectedPeers.first { try? s.send(make(), toPeers: [p], with: .reliable) } }
    }
    static func flush() { q.sync {} }
}

/// 两台 Mac 的时钟差。取最近一段时间里往返最快的一次，既准又能跟上两边时钟慢慢走散
struct Clock {
    private var samples: [(rtt: Double, offset: Double)] = []
    var offset: Double? {
        guard samples.count >= 3 else { return nil }
        // 误差最多是往返的一半；旧样本每隔一次再加 6 µs（两边时钟会慢慢走散）
        return samples.enumerated().min {
            $0.element.rtt / 2 - Double($0.offset) * 0.000006 < $1.element.rtt / 2 - Double($1.offset) * 0.000006
        }?.element.offset
    }
    mutating func add(sent: Double, received: Double, remote: Double) {
        add(rtt: received - sent, offset: (received + sent) / 2 - remote)
    }
    mutating func add(rtt: Double, offset: Double) {
        guard rtt >= 0, rtt < 0.5 else { return }
        samples.append((rtt, offset))
        if samples.count > 150 { samples.removeFirst() }
    }
}

/// 自动缓冲：两台里最紧张的那台刚好够用就行。不够马上加，富余才慢慢减
struct Buffering {
    private(set) var delay = 0.12
    private var low = Double.infinity, remote = false, changed = 0.0, settled = false, margin = 0.026
    mutating func note(_ head: Double, fromRemote: Bool, at t: Double) {
        guard head.isFinite else { return }
        if changed == 0 { changed = t + 1 }      // 刚开始播时引擎启动会卡一下，不算数
        guard t - changed > 0.6 else { return }       // 刚调过，路上还有旧的
        low = min(low, head); remote = remote || fromRemote
        guard remote || (!fromRemote && low < 0.004) else { return }      // 本机自己都来不及了，不用等对方
        if low < 0.008 {
            if settled { margin = min(margin + 0.006, 0.08) }      // 网络会抖：以后多留一点
            set(delay + margin + 0.008 - low, t)
        } else if t - changed > (settled ? 45 : 4) {
            let spare = low - margin
            settled = true
            if spare > 0.004 { set(delay - spare, t) } else { low = .infinity; changed = t }
        }
    }
    private mutating func set(_ v: Double, _ t: Double) {
        delay = min(max(v, 0.03), 1); changed = t; low = .infinity; remote = false
        Env.log(String(format: "delay → %.0f ms", delay * 1000))
    }
}

/// 声音全程在自己的队列里走，不经过主线程：打开菜单、拖窗口不会断音
final class Stream {
    struct Meter { var peak: Float = 0, hz = 0.0, delay = 0.0, drift = 0.0, late = 0, head = Double.infinity }
    private let q = DispatchQueue(label: "duetcast.audio", qos: .userInteractive)
    private let output = Output()
    private let session: MCSession
    private let lock = NSLock()
    private var pipe: Pipe?, up = false      // 由 lock 保护
    private var clock = Clock(), pinger: DispatchSourceTimer?, wire: ClockWire?, fast = 0.0
    private var fixed = 0.0, auto = Buffering(), trim = 0.0, tolerance = 0.012
    private var meter = Meter(), reported = 0.0, closed = false, broken: Double?, retryAt = 0.0, quiet = 0.0
    private let report: (Meter) -> Void, fail: (String) -> Void

    init(_ s: MCSession, report: @escaping (Meter) -> Void, fail: @escaping (String) -> Void) {
        session = s; self.report = report; self.fail = fail
    }
    /// 心跳走自己的队列：主线程就算被系统弹窗卡住，对方也不会以为断线
    private let beats = DispatchQueue(label: "duetcast.beat", qos: .userInitiated)
    private let born = now()
    private var beat: DispatchSourceTimer?, lag = 0.0      // lag 由 lock 保护
    func begin() {
        let t = DispatchSource.makeTimerSource(queue: beats)
        t.schedule(deadline: .now(), repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); let v = self.lag; self.lock.unlock()
            self.send { packet(Kind.beat, v) }
        }
        t.resume(); beat = t
    }
    func tell(lag v: Double) { lock.lock(); lag = v; lock.unlock() }
    func tune(delay: Double, trim: Double, tolerance: Double) {
        q.async { self.fixed = delay / 1000; self.trim = trim / 1000; self.tolerance = tolerance / 1000 }
    }
    private var delay: Double { fixed > 0 ? fixed : auto.delay }
    /// 对方报来的最小余量
    func remote(_ head: Double) { q.async { if self.fixed == 0 { self.auto.note(head, fromRemote: true, at: now()) } } }
    /// 音源方：本机和对方约好同一时刻播
    func captured(_ time: Double, _ hz: Double, _ pcm: Data) {
        q.async {
            guard !self.closed else { return }
            let due = time + self.delay
            // 直连一般零点几秒就好；先不走慢通道，免得积压的旧声音把缓冲撑大
            if due > now(), self.direct || now() - self.born > 4 { self.send(droppable: true) { packet(Kind.audio, due, hz) + pcm } }
            if self.fixed == 0, now() > self.quiet { self.auto.note(due + self.trim - self.output.latency - now(), fromRemote: false, at: now()) }
            self.play(pcm, hz, due)
        }
    }
    /// 收听方：换算成本机时钟再播
    func received(_ due: Double, _ hz: Double, _ pcm: Data) {
        q.async {
            guard !self.closed, let offset = self.clock.offset else { return }
            self.play(pcm, hz, due + offset)
        }
    }
    /// 收听方：每 0.1 秒对一次时，不经过主线程
    func follow() {
        q.async { [self] in
            guard pinger == nil, !closed else { return }
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now(), repeating: 0.1, leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in
                if let self, !self.closed, now() - self.fast > 3 { self.send { packet(Kind.ping, now()) } }
            }
            t.resume(); pinger = t
        }
    }
    /// 发消息：直连通了走直连，否则先走 MCSession
    func send(droppable: Bool = false, _ make: @escaping () -> Data) {
        lock.lock(); let p = up ? pipe : nil; lock.unlock()
        if let p { p.send(droppable: droppable, make) } else { Wire.send(session, make) }
    }
    var direct: Bool { lock.lock(); defer { lock.unlock() }; return up }
    private func attach(_ p: Pipe?) {
        lock.lock(); let old = pipe; pipe = p; up = false; lock.unlock()
        old?.close()
    }
    private func owns(_ p: Pipe) -> Bool { lock.lock(); defer { lock.unlock() }; return pipe === p }
    private func opened(_ p: Pipe) {
        lock.lock(); let ok = pipe === p; if ok { up = true }; lock.unlock()
        Env.log(ok ? "direct link up" : "stale direct link ignored")
    }
    /// 睡醒后重新对时
    func rewind() { q.async { self.clock = Clock() } }

    /// 音源方：开直连和对时端口，准备好后告诉对方
    func host(data: @escaping (Data) -> Void, down: @escaping () -> Void) {
        let key = SymmetricKey(size: .bits256), w = ClockWire(key)
        q.async { self.wire?.close(); self.wire = w }
        attach(Pipe.host(key, port: { [weak self] tcp in
            guard let self, let d = try? JSONEncoder().encode(Route(key: key.withUnsafeBytes { Data($0) }, hosts: Route.addresses(), tcp: tcp, udp: w?.port ?? 0)) else { return }
            Wire.send(self.session) { packet(Kind.route) + d }
        }, up: { [weak self] p in self?.opened(p) }, data: data, down: { [weak self] p in if self?.owns(p) == true { down() } }))
    }
    /// 收听方：按收到的地址连过去
    func join(_ body: Data, data: @escaping (Data) -> Void, down: @escaping () -> Void) {
        guard let r = try? JSONDecoder().decode(Route.self, from: body), r.key.count == 32, r.hosts.count <= 16 else { return }
        let key = SymmetricKey(data: r.key)
        let w = ClockWire(key, r.hosts, r.udp) { [weak self] rtt, offset in
            guard let self else { return }
            self.q.async {
                if now() - self.fast > 3 { self.clock = Clock(); Env.log(String(format: "clock link up, rtt %.2f ms", rtt * 1000)) }
                self.fast = now()
                self.clock.add(rtt: rtt, offset: offset)
            }
        }
        q.async { self.wire?.close(); self.wire = w }
        attach(Pipe.join(key, r.hosts, r.tcp, up: { [weak self] p in self?.opened(p) }, data: data, down: { [weak self] p in if self?.owns(p) == true { down() } }))
    }
    func pong(sent: Double, received: Double, remote: Double) {
        q.async {
            guard now() - self.fast > 3 else { return }      // UDP 通了就不用这条慢的
            self.clock.add(sent: sent, received: received, remote: remote)
        }
    }
    private func play(_ pcm: Data, _ hz: Double, _ due: Double) {
        guard now() >= retryAt else { return }
        let begin = now()
        if begin > quiet { meter.head = min(meter.head, due + trim - output.latency - begin) }
        // 启动声卡会卡住这条队列，之后一小段的“晚到”是自己造成的，不能怪网络
        defer { if now() - begin > 0.03 { quiet = now() + 0.8; meter.head = .infinity } }
        do {
            switch try output.push(pcm, hz, due + trim, tolerance: tolerance) {
            case .played(let p): meter.peak = max(meter.peak, p)
            case .late: meter.late += 1
            case .invalid: return
            }
        } catch {
            // 换输出设备的瞬间可能启动失败：先丢几包重试，3 秒还不行才报错
            if broken == nil { broken = now() }
            retryAt = now() + 0.25
            if let b = broken, now() - b > 3 { closed = true; fail("Check sound output") }
            return
        }
        broken = nil
        meter.hz = hz; meter.delay = delay; meter.drift = output.drift
        if now() - reported > 0.065 {
            reported = now()
            let m = meter; meter = Meter()
            report(m)
        }
    }
    func close() {
        beat?.cancel(); beat = nil
        q.async { self.closed = true; self.pinger?.cancel(); self.pinger = nil; self.wire?.close(); self.wire = nil }
        lock.lock(); let p = pipe; pipe = nil; up = false; lock.unlock()
        p?.close()
    }
    deinit { pinger?.cancel(); beat?.cancel() }
}
