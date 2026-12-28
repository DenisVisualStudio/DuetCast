import AppKit

enum Apps {
    static let spotify = "com.spotify.client", music = "com.apple.Music"
    /// 装了就列出来，不用先打开
    private static let known = [spotify, music, "com.tidal.desktop", "com.amazon.music", "com.deezer.deezer-desktop",
        "com.netease.163music", "com.tencent.QQMusicMac", "com.roon.Roon", "com.coppertino.Vox", "com.apple.podcasts"]
    struct Item: Identifiable, Equatable { let id: String, name: String }

    static func name(_ id: String) -> String {
        if id == spotify { return "Spotify" }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        let n = FileManager.default.displayName(atPath: url.path)
        return n.hasSuffix(".app") ? String(n.dropLast(4)) : n
    }
    static func list(keeping chosen: String) -> (music: [Item], running: [Item]) {
        let music = known.filter { $0 == spotify || $0 == chosen || NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
        var others = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleIdentifier))
        others.insert(chosen)      // 选中的 App 退出后也要留在列表里，否则选择框变空白
        others.subtract(music + [Bundle.main.bundleIdentifier ?? "", "com.apple.finder"])
        func items(_ ids: [String]) -> [Item] {
            ids.map { Item(id: $0, name: name($0)) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return (items(music), items(Array(others)))
    }
}

enum Transport: UInt8, CaseIterable {
    case previous = 10, toggle, next, track
    private var event: String {
        switch self {
        case .previous: return "Prev"
        case .toggle: return "PlPs"
        case .next: return "Next"
        case .track: return "PCtx"
        }
    }
    /// 能控制的 App 和它的 Apple Events 类别。只发上面几条固定命令
    static func suite(_ app: String) -> String? { [Apps.spotify: "spfy", Apps.music: "hook"][app] }

    static func uri(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let id: String
        if text.hasPrefix("spotify:track:") { id = String(text.dropFirst(14)) }
        else if let url = URL(string: text), url.scheme == "https", url.host == "open.spotify.com",
                url.pathComponents.dropLast().last == "track" { id = url.lastPathComponent }
        else { return nil }
        guard id.utf8.count == 22, id.utf8.allSatisfy({ 48...57 ~= $0 || 65...90 ~= $0 || 97...122 ~= $0 }) else { return nil }
        return "spotify:track:" + id
    }
    func execute(_ bundle: String, _ uri: String?) throws {
        guard let suite = Self.suite(bundle), self != .track || bundle == Apps.spotify else { return }
        let name = Apps.name(bundle)
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { throw Issue("Open \(name)") }
        func four(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
        let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
        let e = NSAppleEventDescriptor(eventClass: four(suite), eventID: four(event), targetDescriptor: target, returnID: -1, transactionID: 0)
        if self == .track {
            guard let uri, Self.uri(uri) == uri else { throw Issue("Invalid track") }
            e.setParam(NSAppleEventDescriptor(string: uri), forKeyword: four("----"))
        }
        let code: Int
        do {
            let r = try e.sendEvent(options: [.waitForReply, .canInteract], timeout: 4)
            code = Int(r.paramDescriptor(forKeyword: four("errn"))?.int32Value ?? 0)
        } catch { code = (error as NSError).code }
        if code == -1743 { throw Issue("Allow \(name) under Privacy → Automation") }
        if code != 0 { throw Issue("\(name) did not respond") }
    }
}

enum Samples {
    static func pack(_ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, _ count: Int, _ stride: Int) -> Data {
        var pcm = Data(count: count * 8)
        pcm.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Float.self)
            for i in 0..<count { dst[2 * i] = left[i * stride]; dst[2 * i + 1] = right[i * stride] }
        }
        return pcm
    }
    static func sample(_ raw: UnsafeRawBufferPointer, _ index: Int) -> Float {
        raw.loadUnaligned(fromByteOffset: index * 4, as: Float.self)
    }
}
