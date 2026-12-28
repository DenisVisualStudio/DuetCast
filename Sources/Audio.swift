import AVFoundation
import CoreAudio
import AppKit

func now() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
struct Issue: LocalizedError {
    let message: String
    init(_ s: String) { message = s }
    var errorDescription: String? { message }
}
func check(_ status: OSStatus) throws {
    if status != noErr { throw Issue("Audio error \(status) · Check audio capture access") }
}

enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func array<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, zero: T) -> [T] {
        var a = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == 0, size > 0 else { return [] }
        var out = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.stride)
        let ok = out.withUnsafeMutableBytes { AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0.baseAddress!) }
        return ok == 0 ? Array(out.prefix(Int(size) / MemoryLayout<T>.stride)) : []
    }
    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == 0 else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

final class Capture {
    /// 采集的是哪些进程、哪台输出设备的哪一路。任何一项变了就要重新采集
    struct Target: Equatable {
        var processes: [AudioObjectID]
        var uid: String
        var stream: Int
        var left: Int, right: Int      // 在这一路里的声道序号
        var rate: Double
    }
    private var tap: AudioObjectID = 0, device: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "capture", qos: .userInteractive)
    private var tone: DispatchSourceTimer?
    private(set) var target: Target?

    static func processes(_ bundle: String) -> [AudioObjectID] {
        HAL.array(HAL.system, kAudioHardwarePropertyProcessObjectList, zero: AudioObjectID(0)).filter { id in
            let own = HAL.string(id, kAudioProcessPropertyBundleID) ?? ""
            if own == bundle || own.hasPrefix(bundle + ".") { return true }
            // Safari 的声音由 WebKit 的进程播放
            if bundle == "com.apple.Safari", own == "com.apple.WebKit.GPU" { return true }
            guard let pid = HAL.array(id, kAudioProcessPropertyPID, zero: pid_t(0)).first,
                  let app = NSRunningApplication(processIdentifier: pid) else { return false }
            return app.bundleIdentifier == bundle || app.bundleIdentifier?.hasPrefix(bundle + ".") == true
        }.sorted()
    }
    private static func playing(_ id: AudioObjectID) -> Bool {
        HAL.array(id, kAudioProcessPropertyIsRunningOutput, zero: UInt32(0)).first ?? 0 != 0
    }
    /// 0 没开，1 开着没出声，2 正在输出
    static func score(_ bundle: String) -> Double {
        if let tone = Env.tone { return tone }
        let ids = processes(bundle)
        return ids.isEmpty ? 0 : ids.contains(where: playing) ? 2 : 1
    }
    static func find(_ bundle: String) -> Target? {
        let ids = processes(bundle)
        guard !ids.isEmpty else { return nil }
        let used = (ids.filter(playing) + ids).lazy.compactMap {
            HAL.array($0, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, zero: AudioObjectID(0)).first
        }.first
        guard let dev = used ?? HAL.array(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, zero: AudioObjectID(0)).first,
              let uid = HAL.string(dev, kAudioDevicePropertyDeviceUID) else { return nil }
        let pair = HAL.array(dev, kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput, zero: UInt32(0)).map(Int.init)
        let l = pair.first ?? 1, r = pair.count > 1 ? pair[1] : 2
        // 多路输出的声卡：找到放左声道的那一路
        var stream = 0, first = 1
        for (i, s) in HAL.array(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, zero: AudioObjectID(0)).enumerated() {
            let start = Int(HAL.array(s, kAudioStreamPropertyStartingChannel, zero: UInt32(1)).first ?? 1)
            if start <= l && start >= first { stream = i; first = start }
        }
        let rate = HAL.array(dev, kAudioDevicePropertyNominalSampleRate, zero: Double(0)).first ?? 0
        return Target(processes: ids, uid: uid, stream: stream, left: max(0, l - first), right: max(0, r - first), rate: rate)
    }

    func start(_ bundle: String, deliver: @escaping (Double, Double, Data) -> Void) throws {
        if Env.tone != nil { startTone(deliver); return }
        guard let t = Self.find(bundle) else { throw Issue("Open \(Apps.name(bundle))") }
        // 直接采设备那一路，不用 stereoMixdown：后者在 8 声道声卡上会小 12 dB，还会多一次采样率转换
        let desc = CATapDescription(processes: t.processes, deviceUID: t.uid, stream: UInt(t.stream))
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(desc, &tap))
        guard let fmt = HAL.array(tap, kAudioTapPropertyFormat, zero: AudioStreamBasicDescription()).first,
              fmt.mChannelsPerFrame > 0, fmt.mBitsPerChannel == 32, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0
        else { throw Issue("Unsupported sound output") }
        let rate = fmt.mSampleRate, channels = Int(fmt.mChannelsPerFrame)
        let l = min(t.left, channels - 1), r = min(t.right, channels - 1)
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DuetCast", kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]]
        try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &device))
        // 每次少采一点，尽快送出去
        var frames = UInt32(256), address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        AudioObjectSetPropertyData(device, &address, 0, nil, 4, &frames)
        try check(AudioDeviceCreateIOProcIDWithBlock(&io, device, queue) { _, input, inputTime, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = buffers.first, let base = first.mData?.assumingMemoryBound(to: Float.self) else { return }
            // 用硬件给的采集时间，不用回调时间：回调早晚会抖
            var time = now()
            if inputTime.pointee.mFlags.contains(.hostTimeValid) {
                let t = AVAudioTime.seconds(forHostTime: inputTime.pointee.mHostTime)
                if abs(time - t) < 0.2 { time = t }
            }
            let width = Int(first.mNumberChannels)
            if buffers.count > 1, width == 1 {
                guard max(l, r) < buffers.count, let a = buffers[l].mData, let b = buffers[r].mData else { return }
                let count = Int(min(buffers[l].mDataByteSize, buffers[r].mDataByteSize)) / 4
                guard count > 0 else { return }
                deliver(time, rate, Samples.pack(a.assumingMemoryBound(to: Float.self), b.assumingMemoryBound(to: Float.self), count, 1))
            } else {
                let count = Int(first.mDataByteSize) / 4 / max(width, 1)
                guard count > 0, max(l, r) < width else { return }
                deliver(time, rate, Samples.pack(base + l, base + r, count, width))
            }
        })
        try check(AudioDeviceStart(device, io))
        target = t
    }
    private func startTone(_ deliver: @escaping (Double, Double, Data) -> Void) {
        let t = DispatchSource.makeTimerSource(queue: queue), begin = now()
        var frame = 0, seed: UInt32 = 1
        t.schedule(deadline: .now(), repeating: 0.005, leeway: .milliseconds(1))
        t.setEventHandler {
            while begin + Double(frame + 441) / 44100 < now() {
                // 固定的伪随机噪声，可以用互相关量出两边差多少
                let v = (0..<441).map { _ -> Float in
                    seed = seed &* 1664525 &+ 1013904223
                    return Float(Int32(bitPattern: seed)) / Float(Int32.max) * 0.0005
                }
                deliver(begin + Double(frame) / 44100, 44100, Samples.pack(v, v, 441, 1))
                frame += 441
            }
        }
        t.resume(); tone = t
    }
    deinit {
        tone?.cancel()
        if let io { AudioDeviceStop(device, io); AudioDeviceDestroyIOProcID(device, io) }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
    }
}

/// 按约定时间播放。不设任何增益：声音多大由音乐 App 和这台 Mac 的系统音量决定
final class Output {
    enum Result { case played(Float), late, invalid }
    private(set) var engine = AVAudioEngine(), player = AVAudioPlayerNode()
    private var rate = 0.0
    private var queued = 0.0        // 已排进播放器的帧数
    private var firstDue = 0.0      // 这一轮从什么时候开始播
    private(set) var drift = 0.0    // 平滑后的误差（秒）
    private var skip = 0            // 还要丢掉的帧数
    private var chasing = false     // 正在微调追赶
    private(set) var latency = 0.0  // 声卡 / 音箱自己的延迟
    init() { engine.attach(player) }

    /// 播放器真实排到的时间：按声卡自己的时钟算，时间一长也不会悄悄跑偏
    private func end(_ hz: Double) -> Double? {
        guard player.isPlaying else { return nil }
        guard let node = player.lastRenderTime, node.isHostTimeValid,
              let t = player.playerTime(forNodeTime: node), t.sampleRate > 0
        else { return firstDue + queued / hz }
        return AVAudioTime.seconds(forHostTime: node.hostTime) + (queued - Double(t.sampleTime)) / t.sampleRate
    }
    func push(_ data: Data, _ hz: Double, _ due: Double, tolerance: Double) throws -> Result {
        guard hz.isFinite, (8000...192000).contains(hz), due.isFinite, due < now() + 3,
              data.count > 0, data.count % 8 == 0, data.count <= 65536,
              let f = AVAudioFormat(standardFormatWithSampleRate: hz, channels: 2) else { return .invalid }
        if rate != hz || !engine.isRunning {
            // 换了输出设备或采样率：整套重建，不留旧设备的格式
            player.stop(); engine.stop(); rate = 0
            engine = AVAudioEngine(); player = AVAudioPlayerNode(); engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: f)
            try engine.start()
            rate = hz; restart()
            latency = Self.deviceLatency(engine.outputNode.auAudioUnit.deviceID)
            Env.log(String(format: "output latency %.1f ms", latency * 1000))
        }
        // 提前送出，让声音真正从音箱出来的时刻等于约定时刻
        let due = due - latency
        guard due > now() + 0.003 else { return .late }
        let total = data.count / 8
        var from = 0, silence = 0, bend = 0
        let tail = end(hz)
        if let tail, tail > now() {
            if skip == 0 {
                let e = due - tail
                if e > 0.015 || e < -0.03 {
                    // 差得多：只补或只跳差的那一段，不清空已经排好的声音
                    if e > 0 { silence = Int(e * hz) } else { skip = Int(-e * hz) }
                    drift = 0; chasing = false
                    Env.log(String(format: "jump %+.1f ms", e * 1000))
                } else {
                    drift = drift * 0.95 + e * 0.05
                    if abs(drift) > tolerance { chasing = true } else if abs(drift) < 0.0003 { chasing = false }
                    // 差得少：最多 0.4% 的快慢微调，听不出来，也没有咔哒声
                    if chasing {
                        let most = max(1, total / 250)
                        bend = min(max(Int((drift * hz).rounded()), -most), most)
                    }
                }
            }
            from = min(skip, total); skip -= from
        } else {
            player.stop(); restart()
        }
        let raw = total - from, count = max(raw + (from == 0 ? bend : 0), 0)
        let exact = count == raw, step = Double(raw) / Double(max(count, 1))
        guard count > 0 else { return .played(0) }
        guard let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(count + silence)) else { return .invalid }
        b.frameLength = b.frameCapacity
        var peak: Float = 0
        let valid = data.withUnsafeBytes { bytes -> Bool in
            for c in 0...1 {
                let out = b.floatChannelData![c]
                for i in 0..<silence { out[i] = 0 }
                for i in 0..<count {
                    let v: Float
                    if exact { v = Samples.sample(bytes, (from + i) * 2 + c) }      // 平时逐位原样
                    else {
                        let x = Double(i) * step, k = Int(x), f = Float(x - Double(k))
                        v = Samples.sample(bytes, k * 2 + c) * (1 - f) + Samples.sample(bytes, min(k + 1, raw - 1) * 2 + c) * f
                    }
                    guard v.isFinite else { return false }
                    out[silence + i] = v
                    peak = max(peak, abs(v))
                }
            }
            return true
        }
        guard valid, engine.isRunning else { return .invalid }      // 引擎停着时调 play 会直接崩溃
        player.scheduleBuffer(b)
        if !player.isPlaying {
            firstDue = due
            player.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: due)))
        }
        queued += Double(count + silence)
        return .played(peak)
    }
    private func restart() { queued = 0; drift = 0; skip = 0; chasing = false }
    private static func deviceLatency(_ id: AudioObjectID) -> Double {
        let out = kAudioObjectPropertyScopeOutput
        let rate = HAL.array(id, kAudioDevicePropertyNominalSampleRate, zero: Double(0)).first ?? 0
        guard rate > 0 else { return 0 }
        let device = HAL.array(id, kAudioDevicePropertyLatency, out, zero: UInt32(0)).first ?? 0
        let stream = HAL.array(id, kAudioDevicePropertyStreams, out, zero: AudioObjectID(0)).first
            .flatMap { HAL.array($0, kAudioStreamPropertyLatency, zero: UInt32(0)).first } ?? 0
        return min(Double(device + stream) / rate, 1)
    }
    deinit { player.stop(); engine.stop() }
}
