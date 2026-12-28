import SwiftUI

struct Panel: View {
    @ObservedObject var link: Link
    @ObservedObject var prefs = Prefs.shared
    @State private var apps = Apps.list(keeping: Prefs.shared.source)
    private let workspace = NSWorkspace.shared.notificationCenter

    private func refresh() {
        let new = Apps.list(keeping: prefs.source)
        if new != apps { apps = new }
    }
    @ViewBuilder private var action: some View {
        let button = Button { link.active ? link.stop() : link.start() } label: {
            Text(link.active ? "Stop" : "Connect").frame(width: 135)
        }.controlSize(.large)
        if #available(macOS 26, *) { button.buttonStyle(.glassProminent) } else { button.buttonStyle(.borderedProminent) }
    }
    private var clock: some View {
        Text(String(format: "%d:%02d", link.remaining / 60, link.remaining % 60)).monospacedDigit().foregroundStyle(.secondary)
    }
    @ViewBuilder private var source: some View {
        if link.connected && !link.sending {
            Text(link.remoteApp?.name ?? "…").font(.headline).lineLimit(1)
        } else {
            Picker("Music app", selection: $prefs.source) {
                Section("Music") { ForEach(apps.music) { Text($0.name).tag($0.id) } }
                Section("Running") { ForEach(apps.running) { Text($0.name).tag($0.id) } }
            }.labelsHidden().frame(maxWidth: 210, alignment: .leading)
        }
    }
    @ViewBuilder private var middle: some View {
        if !link.request.isEmpty {
            HStack {
                Text(link.peerName).lineLimit(1)
                Text(link.request).bold().monospacedDigit()
                clock
                Spacer()
                Button("Decline") { link.decline() }
                Button("Allow") { link.approve() }.keyboardShortcut(.defaultAction)
            }
        } else if link.connected {
            HStack {
                Text("Sync")
                Slider(value: $prefs.trim, in: prefs.trimBounds).accessibilityLabel("Sync")
                Text("\(Int(prefs.trim.rounded())) ms").monospacedDigit().frame(width: 60, alignment: .trailing)
                Button { prefs.trim = 0 } label: { Image(systemName: "arrow.counterclockwise") }.buttonStyle(.plain).help("Reset")
            }
        } else if !link.peerName.isEmpty {
            HStack {
                Label(link.peerName, systemImage: "laptopcomputer").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                clock
            }
        } else if link.reconnecting {
            Label("Connects automatically", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.secondary).lineLimit(1)
        } else if link.active && !link.peers.isEmpty {
            ScrollView {
                ForEach(link.peers) { p in
                    Button { link.join(p) } label: {
                        HStack { Image(systemName: "desktopcomputer"); Text(p.peer.displayName); Spacer(); Text("Join") }.padding(5)
                    }.buttonStyle(.bordered)
                }
            }
        } else {
            Label("Click Connect on both Macs", systemImage: "laptopcomputer").foregroundStyle(.secondary).lineLimit(1)
        }
    }
    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Label(link.connected ? link.peerName : "Listen together", systemImage: "hifispeaker.2").lineLimit(1).font(.headline)
                Spacer()
                Text(link.hzLabel).font(.caption).foregroundStyle(.secondary)
                SettingsLink { Image(systemName: "gearshape") }.buttonStyle(.plain).help("Settings").accessibilityLabel("Settings")
            }
            VStack(spacing: 12) {
                HStack(spacing: 16) {
                    Image(systemName: "waveform")
                        .font(.system(size: 27, weight: .medium)).foregroundStyle(.tint)
                        .frame(width: 56, height: 56).background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 15))
                    VStack(alignment: .leading, spacing: 5) {
                        source
                        Text(link.status).foregroundStyle(.secondary).font(.callout).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 3) {
                    ForEach(0..<36, id: \.self) { i in
                        Capsule().fill(Float(i) < sqrt(link.level) * 36 ? Color.accentColor : Color.secondary.opacity(0.2)).frame(height: 8)
                    }
                }.accessibilityHidden(true)
            }.padding(16).frame(height: 123).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
            middle.frame(height: 46)
            if Transport.suite(link.playing) != nil {
                HStack(spacing: 23) {
                    Button { link.control(.previous) } label: { Image(systemName: "backward.fill") }.help("Previous track")
                    Button { link.control(.toggle) } label: { Image(systemName: "playpause.fill").font(.title2) }.help("Play or pause").keyboardShortcut(.space, modifiers: [])
                    Button { link.control(.next) } label: { Image(systemName: "forward.fill") }.help("Next track")
                    if link.playing == Apps.spotify {
                        Divider().frame(height: 20)
                        Button { link.control(.track, NSPasteboard.general.string(forType: .string) ?? "") } label: { Label("Play Link", systemImage: "link") }.help("Play a copied Spotify track link")
                    }
                }.buttonStyle(.plain).disabled(!link.ready)
            }
            if !link.feedback.isEmpty { Text(link.feedback).font(.caption).foregroundStyle(.secondary) }
            action
        }
        .padding(22).frame(width: 394)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(workspace.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in refresh() }
        .onReceive(workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in refresh() }
    }
}

struct SettingsView: View {
    @ObservedObject var prefs = Prefs.shared
    private func time(_ s: Double, zero: String) -> String {
        s == 0 ? zero : s < 60 ? "\(Int(s)) sec" : "\(Int(s / 60)) min"
    }
    private func picker(_ title: String, _ value: Binding<Double>, _ list: [Double], _ text: @escaping (Double) -> String) -> some View {
        Picker(title, selection: value) { ForEach(list, id: \.self) { Text(text($0)).tag($0) } }
    }
    var body: some View {
        Form {
            Section("Pairing") {
                Toggle("Confirm pairing code", isOn: $prefs.confirm).toggleStyle(.switch)
                picker("Pairing code expires after", $prefs.pairing, Prefs.pairingChoices) { time($0, zero: "") }.disabled(!prefs.confirm)
                picker("Stop searching after", $prefs.search, Prefs.searchChoices) { time($0, zero: "Never") }
            }
            Section("Connection") {
                picker("No reply limit", $prefs.lost, Prefs.lostChoices) { time($0, zero: "") }
                picker("Keep reconnecting for", $prefs.reconnect, Prefs.reconnectChoices) { time($0, zero: "Off") }
            }
            Section("Sync") {
                picker("Delay on both Macs", $prefs.delay, Prefs.delayChoices) { $0 == 0 ? "Automatic" : "\(Int($0)) ms" }
                picker("Correct drift above", $prefs.tolerance, Prefs.toleranceChoices) { "\(Int($0)) ms" }
                picker("Sync slider range", $prefs.range, Prefs.rangeChoices) { "± \(Int($0)) ms" }
            }
            HStack {
                Text("DuetCast \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")").foregroundStyle(.secondary)
                Spacer()
                Button("Restore Defaults") { prefs.reset() }
            }
        }
        .formStyle(.grouped).pickerStyle(.menu)
        .frame(width: 394).fixedSize()
    }
}

/// 关掉主窗口就退出，和以前一样；设置窗口单独开着不算
final class Delegate: NSObject, NSApplicationDelegate {
    let link = Link()
    func applicationDidFinishLaunching(_ n: Notification) {
        if Env.quiet { NSApp.setActivationPolicy(.prohibited); NSApp.windows.forEach { $0.alphaValue = 0; $0.orderOut(nil) } }
        guard let name = Env.remote else { return }
        // 只在测试时开：用系统通知代替点击
        DistributedNotificationCenter.default().addObserver(forName: .init("com.denis.DuetCast.test"), object: name, queue: .main) { [link] n in
            let c = (n.userInfo?["do"] as? String ?? "").split(separator: " ", maxSplits: 1).map(String.init)
            let v = c.count > 1 ? c[1] : ""
            switch c.first {
            case "start": link.start()
            case "stop": link.stop()
            case "join": if let p = link.peers.first(where: { $0.peer.displayName == v }) { link.join(p) }
            case "allow": link.approve()
            case "block": Thread.sleep(forTimeInterval: Double(v) ?? 1)      // 模拟主线程被系统弹窗卡住
            case "decline": link.decline()
            case "source": Prefs.shared.source = v
            case "delay": Prefs.shared.delay = Double(v) ?? 0
            case "confirm": Prefs.shared.confirm = v == "1"
            case "pairing": Prefs.shared.pairing = Double(v) ?? 120
            case "trim": Prefs.shared.trim = Double(v) ?? 0
            case "settings": NSApp.mainMenu?.items.first?.submenu?.items.first { $0.keyEquivalent == "," }.map { _ = NSApp.sendAction($0.action!, to: $0.target, from: $0) }
            case "snap":      // 不上屏，直接画成图片
                for (n, view) in [("panel", AnyView(Panel(link: link))), ("settings", AnyView(SettingsView()))] {
                    let h = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark))
                    let w = NSWindow(contentRect: .init(origin: .zero, size: h.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
                    w.isReleasedWhenClosed = false; w.appearance = NSAppearance(named: .darkAqua); w.contentView = h; h.layoutSubtreeIfNeeded()
                    if let r = h.bitmapImageRepForCachingDisplay(in: h.bounds) {
                        h.cacheDisplay(in: h.bounds, to: r)
                        try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: v + "-" + n + ".png"))
                    }
                }
            case "quit": NSApp.terminate(nil)
            default: break
            }
            Env.trace("[\(c.first ?? "")]")
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [link] _ in
            Env.trace("\(name) | \(link.status) | \(link.feedback) | \(link.peerName) | req \(link.request) left \(link.remaining) | sending \(link.sending) | \(link.remoteApp?.name ?? "-") | \(link.hzLabel) | lag \(Int(link.lag)) drift \(String(format: "%+.2f", link.drift * 1000)) ms")
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { !Env.quiet }
}
@main struct DuetCast: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene {
        Window("DuetCast", id: "main") { Panel(link: delegate.link) }.windowResizability(.contentSize)
        Settings { SettingsView() }
    }
}
