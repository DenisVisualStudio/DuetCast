import MultipeerConnectivity
import CryptoKit
import Combine
import AppKit

struct Peer: Identifiable, Equatable { let id: String, nonce: String, confirm: Bool, retrying: Bool?, since: Double, peer: MCPeerID }

/// 邀请里带的内容。proof 只在重连时有，对方凭它免核对配对码
struct Invite: Codable {
    var id: String, code: String, timeout: Double, proof: Data?
    var nonce: String?      // 邀请方这一轮的编号，重新点过 Connect 就会变
    var confirm: Bool?      // 1.2.0 没有这一项，按需要核对处理
    static func sign(_ key: Data, _ nonce: String, _ id: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data((nonce + "|" + id).utf8), using: SymmetricKey(data: key)))
    }
}

final class Link: NSObject, ObservableObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {
    @Published private(set) var active = false
    @Published private(set) var reconnecting = false
    @Published private(set) var connected = false
    @Published private(set) var ready = false
    @Published private(set) var sending = false
    @Published private(set) var status = "Ready"
    @Published private(set) var feedback = ""
    @Published private(set) var peers: [Peer] = []
    @Published private(set) var peerName = ""
    @Published private(set) var request = ""         // 收到的配对码，等本机点 Allow
    @Published private(set) var remaining = 0        // 配对剩余秒数
    @Published private(set) var level: Float = 0
    @Published private(set) var hzLabel = ""
    @Published private(set) var remoteApp: Apps.Item?

    let prefs = Prefs.shared
    private let service = Env.service ?? "duetcast-v3"
    private var ad: MCNearbyServiceAdvertiser?, browser: MCNearbyServiceBrowser?, session: MCSession?
    private var reply: ((Bool, MCSession?) -> Void)?
    private var nonce = "", theirs = "", invited = 0.0, peerID = "", inviter = false, crossed = false, elected = false
    private var stream: Stream?, capture: Capture?
    private var timer: Timer?, ticks = 0, generation = 0
    private var last = 0.0, lastAck = 0.0, lastPlayed = 0.0, signal = 0.0, lateAt = 0.0
    private var began = 0.0, found = 0.0, pairBy = Double.infinity, searchBy = Double.infinity
    private var bond: (id: String, name: String, key: Data, inviter: Bool)?
    private var retryBy: Double? { didSet { if reconnecting != (retryBy != nil) { reconnecting = retryBy != nil } } }
    private var target: MCPeerID?      // 正在连的那一个；别的旧邀请失败与它无关
    private var heard = 0.0             // 最后一次收到对方消息，由 lock 保护，不经过主线程
    private let captures = DispatchQueue(label: "duetcast.capture.control", qos: .userInitiated)
    private let probes = DispatchQueue(label: "duetcast.probe", qos: .userInitiated)      // 只查询，不会被权限弹窗堵住
    private var token = 0, starting: Double?, checking = false, loud = false
    private(set) var drift = 0.0, lag = 0.0
    private var head = Double.infinity
    private var openedAt = 0.0, hosted = 0.0, directAt: Double?, quieted = false
    private var applying = false
    private var activity: NSObjectProtocol?
    private var watch: Set<AnyCancellable> = []
    private let controls = DispatchQueue(label: "duetcast.commands", qos: .userInitiated)

    /// 正在同步的 App：自己是音源看本机选择，否则看对方
    var playing: String { connected && !sending ? remoteApp?.id ?? "" : prefs.source }

    override init() {
        super.init()
        prefs.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.tune(); self?.objectWillChange.send() }.store(in: &watch)
        prefs.$delay.dropFirst().removeDuplicates().sink { [weak self] v in
            guard let self, !self.applying else { return }
            self.send(packet(Kind.delay, v))
        }.store(in: &watch)
        prefs.$confirm.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
            // 正在搜索时改了开关：重新广播，让对方知道
            if let self, self.active, !self.connected, self.peerName.isEmpty, self.retryBy == nil { self.start() }
        }.store(in: &watch)
        prefs.$source.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, self.elected, self.sending else { return }
            self.feedback = ""; self.listen()
        }.store(in: &watch)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            self?.stream?.rewind()      // 睡眠时本机时钟停走，旧的对时结果不能再用
        }.store(in: &watch)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            guard let self, self.connected else { return }
            self.send(packet(Kind.bye)); Wire.flush(); usleep(150_000)
        }.store(in: &watch)
    }

    // MARK: 开始、停止、重连

    func start(_ notice: String = "") {
        let keep = retryBy == nil ? nil : bond
        teardown()
        if keep == nil { bond = nil }
        var name = Env.name ?? Host.current().localizedName ?? "Mac"
        while name.utf8.count > 60 { name.removeLast() }
        let me = MCPeerID(displayName: name)
        let s = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        session = s; s.delegate = self
        nonce = UUID().uuidString
        let a = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: ["id": prefs.id, "nonce": nonce, "confirm": prefs.confirm ? "1" : "0", "since": String(Date().timeIntervalSince1970), "retry": keep == nil ? "0" : "1", "room": Env.room], serviceType: service)
        ad = a; a.delegate = self; a.startAdvertisingPeer()
        let b = MCNearbyServiceBrowser(peer: me, serviceType: service)
        browser = b; b.delegate = self; b.startBrowsingForPeers()
        active = true; feedback = notice
        status = keep == nil ? "Looking for nearby Macs" : "Reconnecting to \(keep!.name)"
        last = now()
        searchBy = keep == nil && prefs.search > 0 ? now() + prefs.search : .infinity
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)      // 打开菜单、拖滑块时心跳也不能停
        timer = t
    }
    /// 用户按停止，或者没必要再试
    func stop(_ reason: String = "Ready") {
        send(packet(Kind.bye))
        teardown()
        bond = nil; retryBy = nil; active = false; status = reason
    }
    /// 旧会话先切断回调，过一会儿再断开，最后才释放。
    /// 直接放手的话，MCSession 会在销毁途中还回调我们，造成重复释放而闪退（1.2.0 实测）
    private static let closing = DispatchQueue(label: "duetcast.closing", qos: .utility)
    private static func retire(_ s: MCSession?, _ a: MCNearbyServiceAdvertiser?, _ b: MCNearbyServiceBrowser?) {
        s?.delegate = nil; a?.delegate = nil; b?.delegate = nil
        a?.stopAdvertisingPeer(); b?.stopBrowsingForPeers()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {      // 留一点时间把“停止”发出去
            closing.async { s?.disconnect() }      // 实测会卡 0.7 秒，不放在主线程
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { withExtendedLifetime((s, a, b)) {} }
        }
    }
    private func teardown() {
        generation += 1
        timer?.invalidate(); timer = nil
        dropCapture(); stream?.close(); stream = nil; publish()
        reply?(false, nil); reply = nil
        Self.retire(session, ad, browser)
        session = nil; ad = nil; browser = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        connected = false; ready = false; sending = false; elected = false; inviter = false; crossed = false
        peers = []; peerName = ""; peerID = ""; theirs = ""; target = nil; request = ""; remaining = 0; remoteApp = nil
        directAt = nil; quieted = false; loud = false
        level = 0; hzLabel = ""; feedback = ""; signal = 0; lastAck = 0; lastPlayed = 0; lateAt = 0
        pairBy = .infinity; searchBy = .infinity
    }
    /// 连接意外断了：在设定时间内自动连回同一台
    private func lost(_ reason: String) {
        Env.log("lost: \(reason), connected=\(connected) direct=\(stream?.direct ?? false)")
        guard prefs.reconnect > 0 else { stop(reason); return }
        guard let bond else { start(reason); return }      // 还没换好密钥就断了：回到搜索，重新配对
        let by = retryBy ?? now() + prefs.reconnect
        guard now() < by else { stop("Disconnected · Try again"); return }
        retryBy = by
        teardown()
        active = true; status = "Reconnecting to \(bond.name)"
        let g = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if let self, self.generation == g, self.active { self.start() }
        }
    }

    // MARK: 配对

    func join(_ p: Peer) {
        guard let session, peerName.isEmpty else { return }
        let key = bond?.id == p.id && retryBy != nil ? bond?.key : nil
        let code = String(Int.random(in: 1000...9999)), ask = key == nil && (prefs.confirm || p.confirm)
        let limit = key != nil ? 10 : ask ? prefs.pairing : 20
        guard let context = try? JSONEncoder().encode(Invite(id: prefs.id, code: code, timeout: limit, proof: key.map { Invite.sign($0, p.nonce, prefs.id) }, nonce: nonce, confirm: ask)) else { return }
        inviter = true; target = p.peer; peerName = p.peer.displayName; peerID = p.id; feedback = ""; theirs = p.nonce; invited = now()
        pairBy = now() + limit; remaining = Int(limit)
        browser?.invitePeer(p.peer, to: session, withContext: context, timeout: limit)
        if key == nil { status = ask ? "Confirm \(code) on the other Mac" : "Connecting" }
    }
    func approve() {
        guard let reply else { return }
        request = ""; status = "Connecting"; pairBy = now() + 20
        self.reply = nil; reply(true, session)
    }
    func decline() { start() }

    func advertiser(_ a: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer p: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            guard self.ad === a, let context, let i = try? JSONDecoder().decode(Invite.self, from: context),
                  i.code.count == 4, i.code.allSatisfy({ "0"..."9" ~= $0 }), i.timeout.isFinite else { invitationHandler(false, nil); return }
            if let proof = i.proof {
                // 两边同时在重连、或我这边点过 Join：凭证对就接受，不互相拒绝
                guard let bond = self.bond, self.retryBy != nil, bond.id == i.id, !self.connected,
                      HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data((self.nonce + "|" + i.id).utf8), using: SymmetricKey(data: bond.key))
                else { invitationHandler(false, nil); return }
                if !self.peerName.isEmpty {
                    if self.inviter {
                        if now() - self.invited < 3 && self.prefs.id < i.id { invitationHandler(false, nil); return }      // 同时发的，以我的为准
                    } else { invitationHandler(false, nil); self.start(); return }      // 对方重来过，我还在等它的旧邀请：一起从头来
                }
                self.inviter = false; self.target = p
                self.peerName = p.displayName; self.peerID = i.id; self.pairBy = now() + 20
                invitationHandler(true, self.session); return
            }
            if self.connected { invitationHandler(false, nil); return }
            if self.peerID == i.id, !self.peerName.isEmpty {
                if self.inviter {
                    // 真的同时按下：编号小的那边算邀请方。
                    // 对方重新点过 Connect，或者我的邀请早就发了：我那份已经作废，必须接受对方的，不然永远连不上
                    let together = now() - self.invited < 3 && (i.nonce == nil || i.nonce == self.theirs)
                    if together && self.prefs.id < i.id { invitationHandler(false, nil); return }
                    self.inviter = false; self.crossed = true
                } else if let old = self.reply {
                    self.reply = nil; old(false, nil)      // 同一台重新发来邀请：换成新的
                } else {
                    invitationHandler(false, nil); self.start(); return      // 正在连它的旧邀请：两边都从头来
                }
            } else if self.retryBy != nil {
                // 对方重开过，不记得之前的配对了：当成新的连接
                guard self.bond?.id == i.id, self.peerName.isEmpty else { invitationHandler(false, nil); return }
                self.retryBy = nil; self.bond = nil
            } else {
                guard self.peerName.isEmpty else { invitationHandler(false, nil); return }
            }
            self.theirs = i.nonce ?? ""
            self.target = p; self.peerName = p.displayName; self.peerID = i.id; self.reply = invitationHandler
            self.pairBy = now() + min(max(i.timeout, 5), 300)      // 以邀请方的有效期为准
            self.feedback = ""
            // 两边都没开核对：对方点了、我也点了，直接接受
            guard self.prefs.confirm || i.confirm != false else { self.approve(); return }
            self.request = i.code; self.status = "Check the pairing code"
            self.countdown()
            if !Env.quiet { NSApp.requestUserAttention(.criticalRequest) }
        }
    }
    func browser(_ b: MCNearbyServiceBrowser, foundPeer p: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        DispatchQueue.main.async {
            guard self.browser === b, !self.connected, let id = info?["id"], let nonce = info?["nonce"], id != self.prefs.id, info?["room"] ?? "" == Env.room else { return }
            let since = info?["since"].flatMap(Double.init) ?? 0
            let peer = Peer(id: id, nonce: nonce, confirm: info?["confirm"] != "0", retrying: info?["retry"].map { $0 == "1" }, since: since, peer: p)
            if let old = self.peers.first(where: { $0.id == id }), old.since > since { return }      // 系统迟到的旧广播
            self.peers.removeAll { $0.id == id }      // 对方重开过：只留新的
            self.peers.append(peer); self.found = now()
            if self.inviter, self.peerID == id, self.theirs != nonce {
                // 对方重新来过，旧邀请到不了了。重连时直接重发；第一次配对回到列表
                guard self.retryBy != nil else { self.start(); return }
                self.inviter = false; self.target = nil; self.peerName = ""; self.peerID = ""; self.pairBy = .infinity
            }
            if self.retryBy != nil, self.bond?.id == id, peer.retrying == false {
                self.retryBy = nil; self.start(); return      // 对方重开过，没有旧配对可以接：重新连
            }
            if self.retryBy != nil {
                if let bond = self.bond, bond.id == id, bond.inviter { self.join(peer) }
            } else if self.peerName.isEmpty { self.status = "Choose a Mac" }
        }
    }
    func browser(_ b: MCNearbyServiceBrowser, lostPeer p: MCPeerID) {
        DispatchQueue.main.async {
            guard self.browser === b else { return }
            self.peers.removeAll { $0.peer == p }
            if self.peers.isEmpty && self.peerName.isEmpty && self.retryBy == nil { self.status = "Looking for nearby Macs" }
        }
    }
    func advertiser(_ a: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { if self.ad === a { self.stop("Check Local Network access") } }
    }
    func browser(_ b: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { if self.browser === b { self.stop("Check Local Network access") } }
    }

    // MARK: 连接

    func session(_ s: MCSession, peer p: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard self.session === s else { return }
            if state == .connected && !self.connected { self.opened(s) }
            guard state == .notConnected else { return }
            Env.log("session: notConnected, connected=\(self.connected) direct=\(self.stream?.direct ?? false)")
            guard self.target == p else { return }      // 作废的旧邀请，不影响现在这条
            if self.connected {
                // 直连还通着就不受影响。对方可能比我先切到直连，给它一点时间
                let g = self.generation
                DispatchQueue.main.asyncAfter(deadline: .now() + (self.stream?.direct == true ? 0 : 3)) {
                    if self.generation == g, self.connected, self.stream?.direct != true { self.lost("Disconnected · Try again") }
                }
            }
            else if self.retryBy != nil { self.lost("Disconnected · Try again") }
            else if self.crossed { return }        // 只是自己那份邀请被让掉了，对方的还有效
            else { self.start(self.inviter ? "Declined" : "Could not connect") }
        }
    }
    private func opened(_ s: MCSession) {
        connected = true; last = now(); pairBy = .infinity; searchBy = .infinity; remaining = 0; feedback = ""
        status = "Synchronizing"
        ad?.stopAdvertisingPeer(); browser?.stopBrowsingForPeers(); peers = []
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Playing in sync")
        let st = Stream(s, report: { [weak self] m in
            DispatchQueue.main.async { if let self, self.session === s { self.metered(m) } }
        }, fail: { [weak self] text in
            DispatchQueue.main.async { if let self, self.session === s { self.stop(text) } }
        })
        lock.lock(); heard = now(); lock.unlock()
        stream = st; tune(); publish(); st.begin()
        Env.log("connected, inviter=\(inviter) retry=\(retryBy != nil)")
        openedAt = now()
        if Env.fault == "acceptor" { inviter = false }
        if inviter { share() } else { measure { [weak self] v in self?.send(packet(Kind.score, v)) } }
    }
    /// 把重连用的密钥告诉对方。重连时沿用旧的：新密钥若没送到就断线，两边会对不上
    private func share() {
        let key = bond?.id == peerID ? bond!.key : SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        bond = (peerID, peerName, key, true)
        if Env.fault != "nokey" { send(packet(Kind.bond) + key) }
    }
    /// 只由邀请方决定谁是音源，两边不会各算各的
    private func score(_ other: Double) {
        guard [0, 1, 2].contains(other) else { return }
        if !inviter {
            // 只有应答方会发活跃度。两边都成了应答方（邀请交叉）时，编号小的来分配角色，否则会一起等下去
            guard !elected, prefs.id < peerID else { return }
            inviter = true; share(); Env.log("took over as inviter")
        }
        guard elected else { measure { [weak self] in self?.elect($0, other) }; return }
        send(packet(Kind.role, sending ? 0 : 1))
    }
    private func elect(_ mine: Double, _ other: Double) {
        if !elected {
            guard mine + other > 0 else { status = "Open your music app on either Mac"; return }
            sending = mine >= other
            send(packet(Kind.role, sending ? 0 : 1))      // 对方要先知道角色，才认后面的消息
            begin()
        }
    }
    private func begin() {
        elected = true; retryBy = nil; signal = now(); began = now()
        status = "Synchronizing"
        Env.log("role: \(sending ? "source" : "listener")")
        if sending {
            send(packet(Kind.delay, prefs.delay))
            if let s = session, let stream { host(stream, s) }
            listen()
        }
        else { stream?.follow() }
    }
    private func host(_ stream: Stream, _ s: MCSession) {
        hosted = now()
        stream.host(data: { [weak self] d in self?.arrived(d, s) }, down: down(s))
    }
    /// 采集本机选中的 App；没打开就先等着，打开后自动接上
    private func listen() {
        let app = prefs.source
        send(packet(Kind.source) + Data((app + "\n" + Apps.name(app)).utf8.prefix(300)))
        guard let stream else { return }
        dropCapture()
        let mine = token
        starting = now()
        // 第一次采集会弹系统权限，要等人点。绝不能放在主线程上等
        captures.async { [weak self, weak stream] in
            let r = Result { () throws -> Capture in
                let c = Capture()
                if Env.fault == "prompt" { Thread.sleep(forTimeInterval: 14) }
                try c.start(app) { [weak stream] time, hz, pcm in stream?.captured(time, hz, pcm) }
                return c
            }
            DispatchQueue.main.async {
                guard let self, self.token == mine else { return }
                self.starting = nil
                switch r {
                case .success(let c): self.capture = c; self.ready = true; self.signal = now(); Env.log("capture on: \(app)")
                case .failure(let e): self.ready = false; self.level = 0; self.status = e.localizedDescription; Env.log("capture failed: \(e.localizedDescription)")
                }
            }
        }
    }
    private func dropCapture() {
        token += 1; starting = nil; checking = false
        guard let c = capture else { return }
        capture = nil
        captures.async { withExtendedLifetime(c) {} }      // 关闭声卡也可能要等，同样不占主线程
    }
    private func measure(_ then: @escaping (Double) -> Void) {
        let app = prefs.source, g = generation
        probes.async { [weak self] in
            let v = Capture.score(app)
            DispatchQueue.main.async { if let self, self.generation == g { then(v) } }
        }
    }
    /// App 重开、多出一个发声进程、换了输出设备：重新接上
    private func recheck() {
        guard !checking, starting == nil else { return }
        checking = true
        let app = prefs.source, mine = token
        probes.async { [weak self] in
            let t = Capture.find(app), playing = Capture.score(app) == 2
            DispatchQueue.main.async {
                guard let self, self.token == mine else { return }
                self.checking = false; self.loud = playing
                if self.capture == nil ? t != nil : t != self.capture?.target { self.listen() }
            }
        }
    }
    private func tune() { stream?.tune(delay: prefs.delay, trim: prefs.trim, tolerance: prefs.tolerance) }

    private func countdown() { let r = Int(max(0, pairBy - now()).rounded(.up)); if remaining != r { remaining = r } }

    private func tick() {
        ticks += 1
        if !connected {
            if let retryBy, now() > retryBy { stop("Disconnected · Try again"); return }
            if !peerName.isEmpty {
                countdown()
                if now() > pairBy { retryBy == nil ? start("Pairing code expired") : lost("Pairing timed out") }
            } else if now() > searchBy { stop("No Mac found") }
            else if retryBy == nil, !prefs.confirm, peers.count == 1, let p = peers.first, !p.confirm, p.retrying != true, prefs.id < p.id, now() - found > 1 {
                join(p)      // 只找到一台、两边都不用核对：编号小的那边主动连。找到多台时让用户选
            }
            else if peers.isEmpty && retryBy == nil && now() - last > 15 { status = "Open the same version on both Macs" }
            return
        }
        lock.lock(); last = max(last, heard); lock.unlock()
        if retryBy != nil, now() - openedAt > 5 { retryBy = nil }      // 已经连稳，下次断线重新计时
        if now() - last > prefs.lost { lost("No reply · Check the other Mac"); return }
        if !elected {
            if !inviter { measure { [weak self] v in if self?.elected == false { self?.send(packet(Kind.score, v)) } } }
            return
        }
        stream?.tell(lag: sending ? lag : 0)
        if sending, let s = session, let stream, !stream.direct, now() - hosted > 8 { host(stream, s) }      // 直连没接上：换端口再试
        // 直连稳定后把配对通道关掉：它会一直占着 AWDL，和 Wi-Fi 抢信道，延迟忽高忽低
        if let stream, stream.direct {
            if directAt == nil { directAt = now() }
            else if let d = directAt, !quieted, now() - d > 3 { quieted = true; let s = session; Self.closing.async { s?.disconnect() }; Env.log("pairing channel closed") }
        }
        if now() - lastPlayed > 0.4 && level != 0 { level = 0 }
        if sending && ticks % 4 == 0 && Env.tone == nil { recheck() }
        if sending, let starting {
            if now() - starting > 1 && status != "Allow audio recording" { status = "Allow audio recording" }
            return
        }
        if sending && capture == nil { return }
        let text: String
        if !sending && now() - lateAt < 1.5 { text = prefs.delay == 0 ? "Adjusting delay" : "Audio arrives late · Raise Delay" }
        else if now() - signal > 1.5 { text = sending && lastPlayed - lastAck > 2 ? "Waiting for the other Mac" : sending && loud && now() - signal > 5 ? "No sound · Check Privacy → System Audio Recording" : "Connected · No sound" }
        else { text = "In sync" }
        if status != text { status = text }
    }
    private func metered(_ m: Stream.Meter) {
        if m.hz > 0 {
            if sending { lag = m.delay * 1000 }
            let l = String(format: "%g kHz · %.0f ms", m.hz / 1000, lag)
            if hzLabel != l { hzLabel = l }
        }
        level = m.peak; lastPlayed = now(); drift = m.drift; head = min(head, m.head)
        if m.late > 2, now() - began > 3 { lateAt = now() }      // 刚开始播时晚到几包很正常
        guard !sending else { return }
        last = now()
        if m.peak > 0.0001 { signal = now() }
        if now() - lastAck > 0.3 { lastAck = now(); send(packet(Kind.ack, now() - signal < 0.5 ? 1 : 0, head.isFinite ? head : 9)); head = .infinity }
    }
    private func send(_ data: Data) {
        guard let session, connected else { return }
        if let stream { stream.send { data } } else { Wire.send(session) { data } }      // 真断了会走超时或断开回调
    }

    func session(_ s: MCSession, didReceive data: Data, fromPeer p: MCPeerID) { arrived(data, s) }

    private func arrived(_ data: Data, _ s: MCSession) {
        guard data.count >= 17, data.count <= 65553 else { return }
        let t = now(), kind = data[0], body = Data(data.dropFirst(17))
        let a = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: Double.self) }
        let b = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 9, as: Double.self) }
        guard a.isFinite, b.isFinite else { return }
        lock.lock(); heard = max(heard, t); lock.unlock()
        // 回应对时不等主线程，往返时间才准
        if kind == Kind.ping { (live(s) ?? stream(s)).map { $0.send { packet(Kind.pong, a, now()) } } }
        if kind == Kind.audio, let st = live(s) { st.received(a, b, body); return }
        if kind == Kind.pong, let st = live(s) { st.pong(sent: a, received: t, remote: b) }
        DispatchQueue.main.async {
            guard self.session === s else { return }
            if !self.connected { self.opened(s) }      // 消息可能比“已连接”先到
            self.last = max(self.last, t)
            self.handle(kind, a, b, body, t)
        }
    }
    private func handle(_ kind: UInt8, _ a: Double, _ b: Double, _ body: Data, _ t: Double) {
        switch kind {
        case Kind.bye: Env.log("bye"); retryBy = nil; bond = nil; start("Stopped on the other Mac"); return      // 回到搜索：对方再点 Connect 就能连上
        case Kind.bond: if !inviter, body.count == 32 { bond = (peerID, peerName, body, false) }
        case Kind.score: score(a)
        case Kind.role: if !inviter, !elected { sending = a == 1; begin(); publish() }
        case Kind.delay:
            if Prefs.delayChoices.contains(a), a != prefs.delay { applying = true; prefs.delay = a; applying = false }
        case Kind.source where !sending:
            let parts = String(decoding: body.prefix(300), as: UTF8.self).split(separator: "\n", maxSplits: 1).map(String.init)
            if parts.count == 2 { remoteApp = .init(id: parts[0], name: String(parts[1].prefix(60))); ready = true; feedback = "" }
        case Kind.ack where sending:
            lastAck = t
            if a == 1 { signal = t }
            if b < 5 { stream?.remote(b) }
        case Kind.beat where !sending: lag = a
        case Kind.route where elected && !sending:
            if let s = session { stream?.join(body, data: { [weak self] d in self?.arrived(d, s) }, down: down(s)) }
        case Kind.failed where !sending: feedback = String(decoding: body.prefix(120), as: UTF8.self)
        default:
            if elected, sending, body.count <= 64, let c = Transport(rawValue: kind) { control(c, String(decoding: body, as: UTF8.self)) }
        }
        publish()
    }
    private func down(_ s: MCSession) -> () -> Void {
        { [weak self] in DispatchQueue.main.async { if let self, self.session === s, self.connected { self.lost("Disconnected · Try again") } } }
    }
    // 声音消息在网络线程到达，这里取当前的 Stream，不碰主线程的状态
    private let lock = NSLock()
    private var current: (session: MCSession, stream: Stream)?, any: (session: MCSession, stream: Stream)?
    private func publish() {
        lock.lock(); defer { lock.unlock() }
        if let session, let stream { any = (session, stream) } else { any = nil }
        if let session, let stream, !sending, elected { current = (session, stream) } else { current = nil }
    }
    private func live(_ s: MCSession) -> Stream? {
        lock.lock(); defer { lock.unlock() }
        return current?.session === s ? current?.stream : nil
    }

    private func stream(_ s: MCSession) -> Stream? {
        lock.lock(); defer { lock.unlock() }
        return any?.session === s ? any?.stream : nil
    }

    // MARK: 播放控制

    func control(_ command: Transport, _ value: String = "") {
        let app = playing
        guard ready, Transport.suite(app) != nil, let s = session else { return }
        let uri = Transport.uri(value)
        if command == .track && uri == nil { feedback = "Copy a Spotify track link first"; return }
        feedback = ""
        if !sending { send(packet(command.rawValue) + Data((uri ?? "").utf8)); return }
        controls.async { [weak self] in
            do { try command.execute(app, uri) }
            catch {
                DispatchQueue.main.async {
                    guard let self, self.session === s else { return }
                    self.feedback = error.localizedDescription
                    self.send(packet(Kind.failed) + Data(("Other Mac: " + error.localizedDescription).utf8))
                }
            }
        }
    }

    func session(_ s: MCSession, didReceive stream: InputStream, withName name: String, fromPeer p: MCPeerID) {}
    func session(_ s: MCSession, didStartReceivingResourceWithName name: String, fromPeer p: MCPeerID, with progress: Progress) {}
    func session(_ s: MCSession, didFinishReceivingResourceWithName name: String, fromPeer p: MCPeerID, at url: URL?, withError error: Error?) {}
}
