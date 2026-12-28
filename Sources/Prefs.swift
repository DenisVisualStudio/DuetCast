import Foundation
import os

/// 测试开关只从环境变量读，正常打开时全部关闭
enum Env {
    static let all = ProcessInfo.processInfo.environment
    static let store = all["DUET_SUITE"].flatMap { UserDefaults(suiteName: $0) } ?? .standard
    static let name = all["DUET_NAME"]
    static let tone = all["DUET_TONE"].flatMap(Double.init)      // 用测试音代替采集，值是活跃度 1 或 2
    static let room = all["DUET_ROOM"] ?? ""      // 测试实例只认同一房间，不会连到正式在用的
    static let service = all["DUET_SERVICE"]      // 测试专用的服务名，正式版搜不到
    static let fault = all["DUET_FAULT"]      // 联测时故意制造故障：acceptor / nokey / prompt
    static let quiet = all["DUET_QUIET"] == "1"
    static let remote = all["DUET_REMOTE"]
    private static let logger = Logger(subsystem: "com.denis.DuetCast", category: "link")
    /// 只给测试看，不进系统日志
    static func trace(_ text: @autoclosure () -> String) {
        if all["DUET_LOG"] == "1" { FileHandle.standardError.write(Data((text() + "\n").utf8)) }
    }
    /// 只记状态变化，不记密钥和配对码。看日志：log show --predicate 'subsystem == "com.denis.DuetCast"'
    static func log(_ text: @autoclosure () -> String) {
        let t = text()
        logger.notice("\(t, privacy: .public)")
        if all["DUET_LOG"] == "1" { FileHandle.standardError.write(Data((t + "\n").utf8)) }
    }
}

final class Prefs: ObservableObject {
    static let shared = Prefs()
    private let store = Env.store

    // 可选值。时间单位秒，0 = 关闭 / 不限
    static let pairingChoices = [30.0, 60, 120, 300]
    static let searchChoices = [120.0, 300, 600, 0]
    static let reconnectChoices = [0.0, 30, 120, 300]
    static let lostChoices = [5.0, 8, 15, 30]
    // 单位毫秒，缓冲 0 = 自动
    static let delayChoices = [0.0, 40, 60, 80, 120, 200, 300, 500, 1000]
    static let toleranceChoices = [1.0, 2, 5, 10, 25]
    static let rangeChoices = [60.0, 120, 250, 500]

    /// 连接前是否核对四位数。默认关：两边都点了 Connect 就直接连
    @Published var confirm: Bool { didSet { store.set(confirm, forKey: "confirm") } }
    @Published var pairing: Double { didSet { store.set(pairing, forKey: "pairing") } }
    @Published var search: Double { didSet { store.set(search, forKey: "search") } }
    @Published var reconnect: Double { didSet { store.set(reconnect, forKey: "reconnect") } }
    @Published var lost: Double { didSet { store.set(lost, forKey: "lost") } }
    @Published var delay: Double { didSet { store.set(delay, forKey: "delay"); clampTrim() } }
    @Published var tolerance: Double { didSet { store.set(tolerance, forKey: "tolerance") } }
    @Published var range: Double { didSet { store.set(range, forKey: "range"); clampTrim() } }
    @Published var trim: Double { didSet { store.set(trim, forKey: "trim") } }
    @Published var source: String { didSet { store.set(source, forKey: "source") } }
    /// 本机的固定编号，只用来认出同一台 Mac
    let id: String

    /// 提前量不能超过缓冲，否则声音还没到就该播了
    var trimBounds: ClosedRange<Double> { -(delay == 0 ? range : min(range, max(0, delay - 40)))...range }

    private init() {
        func pick(_ key: String, _ list: [Double], _ fallback: Double) -> Double {
            guard let v = Env.store.object(forKey: key) as? Double, list.contains(v) else { return fallback }
            return v
        }
        confirm = Env.store.bool(forKey: "confirm")
        pairing = pick("pairing", Self.pairingChoices, 120)
        search = pick("search", Self.searchChoices, 0)
        reconnect = pick("reconnect", Self.reconnectChoices, 120)
        lost = pick("lost", Self.lostChoices, 8)
        delay = pick("delay", Self.delayChoices, 0)
        tolerance = pick("tolerance", Self.toleranceChoices, 2)
        range = pick("range", Self.rangeChoices, 60)
        trim = Env.store.double(forKey: "trim")
        source = Env.store.string(forKey: "source") ?? "com.spotify.client"
        id = Env.store.string(forKey: "id") ?? UUID().uuidString
        store.set(id, forKey: "id")
        clampTrim()
    }
    private func clampTrim() {
        let v = min(max(trim.isFinite ? trim : 0, trimBounds.lowerBound), trimBounds.upperBound)
        if v != trim { trim = v }
    }
    func reset() {
        confirm = false; pairing = 120; search = 0; reconnect = 120; lost = 8
        delay = 0; tolerance = 2; range = 60
    }
}
