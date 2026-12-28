import QuartzCore
import Foundation

/// 正式包也写：一次竖滑从「手指抬起」到「画面真正动起来」各段耗时，以及这段时间主线程掉帧情况。
/// DDSWIPET lift→active / active→rate / rate→playing / playing→move（毫秒），maxGap = 最长一帧间隔（>34ms 肉眼可见顿挫）。
@MainActor
enum DYSwipeProbe {
    private static var liftAt: CFTimeInterval = 0
    private static var activeAt: CFTimeInterval = 0
    private static var rateAt: CFTimeInterval = 0
    private static var playingAt: CFTimeInterval = 0
    private static var id = ""
    private static var link: CADisplayLink?
    private static var lastFrame: CFTimeInterval = 0
    private static var maxGap: CFTimeInterval = 0
    private static var drops = 0
    private static let target = Tick()

    static func lift() {
        guard DDFrameRateCap.liveProbes else { return }
        liftAt = CACurrentMediaTime(); activeAt = 0; rateAt = 0; playingAt = 0
        maxGap = 0; drops = 0; lastFrame = 0
        link?.invalidate()
        let l = CADisplayLink(target: target, selector: #selector(Tick.tick(_:)))
        l.preferredFrameRateRange = DDFrameRateCap.probe
        l.add(to: .main, forMode: .common)
        link = l
        // 1.2 秒后收尾（没走完的也记下，方便看卡在哪段）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { finish(moved: nil) }
    }
    static func active(_ vid: String) { id = vid; if activeAt == 0 { activeAt = CACurrentMediaTime() } }
    static func rate() { if rateAt == 0 { rateAt = CACurrentMediaTime() } }
    static func playing() { if playingAt == 0 { playingAt = CACurrentMediaTime() } }
    static func moved() { finish(moved: CACurrentMediaTime()) }

    /// 阶段打点：长帧发生时，把这帧前后 150ms 内做过什么事打出来，定位主线程被谁占住
    private static var marks: [(t: CFTimeInterval, s: String)] = []
    static func mark(_ text: String) {
        guard DDFrameRateCap.liveProbes else { return }
        let now = CACurrentMediaTime()
        marks.append((now, text))
        if marks.count > 200 { marks.removeFirst(100) }
    }

    fileprivate static func frame(_ ts: CFTimeInterval) {
        if lastFrame > 0 {
            let gap = ts - lastFrame
            maxGap = max(maxGap, gap)
            if gap > 0.034 {
                drops += 1
                let from = ts - gap - 0.02
                let near = marks.filter { $0.t >= from && $0.t <= ts }.map { "\(Int(($0.t - from) * 1000)):\($0.s)" }
                DYLiveModel.log("DDLONGFRAME gap=\(Int(gap * 1000))ms marks=\(near.joined(separator: " | "))")
            }
        }
        lastFrame = ts
    }

    private static func finish(moved: CFTimeInterval?) {
        guard link != nil, liftAt > 0 else { return }
        link?.invalidate(); link = nil
        func ms(_ a: CFTimeInterval, _ b: CFTimeInterval) -> String { a > 0 && b > 0 ? String(Int((b - a) * 1000)) : "-" }
        let m = moved ?? 0
        DYLiveModel.log("DDSWIPET \(id) lift→active=\(ms(liftAt, activeAt)) active→rate=\(ms(activeAt, rateAt)) rate→playing=\(ms(rateAt, playingAt)) playing→move=\(ms(playingAt, m)) total=\(ms(liftAt, m))ms maxGap=\(Int(maxGap * 1000))ms drops=\(drops)")
        liftAt = 0
    }

    private final class Tick: NSObject {
        @objc func tick(_ l: CADisplayLink) { MainActor.assumeIsolated { DYSwipeProbe.frame(l.timestamp) } }
    }
}

import AVFoundation
import UIKit
import os

/// 前台仅为蓝牙输出保留静音音轨，避免切片时重连；扬声器等输出不应被静音引擎持续占用。
@MainActor enum DDAudioKeepAlive {
    private static var engine: AVAudioEngine?
    private static var observers: [NSObjectProtocol] = []
    private static var wanted = false
    private static let lifecycle: [NSObjectProtocol] = {
        let nc = NotificationCenter.default
        return [
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { DYLiveModel.log("DDLIFE background now=\(DDNowPlaying.id.suffix(6))@\(String(format: "%.1f", DDNowPlaying.time))"); stop() }
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { DYLiveModel.log("DDLIFE foreground now=\(DDNowPlaying.id.suffix(6))@\(String(format: "%.1f", DDNowPlaying.time))") }
            },
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { if wanted { start() } }
            },
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { reconcileRoute() }
            },
        ]
    }()

    private static let queue = DispatchQueue(label: "douduo.keepalive", qos: .userInitiated)
    private static var starting = false
    private nonisolated static let generation = OSAllocatedUnfairLock(initialState: 0)

    private static var canRun: Bool {
        wanted && UIApplication.shared.applicationState != .background && hasBluetoothOutput
    }

    private nonisolated static var hasBluetoothOutput: Bool {
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            switch $0.portType {
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: return true
            default: return false
            }
        }
    }

    private nonisolated static func mayStart(_ gen: Int) -> Bool {
        // The route can change before its notification reaches the main queue.
        hasBluetoothOutput && generation.withLock { $0 == gen }
    }

    private static func reconcileRoute() {
        if canRun { start() }
        else if engine != nil || starting { stop() }
    }

    static func start() {
        _ = lifecycle
        wanted = true
        guard canRun else { return }
        let gen = generation.withLock { $0 }
        if let engine {
            if !engine.isRunning {
                queue.async {
                    guard !engine.isRunning, mayStart(gen) else { return }
                    try? engine.start()
                }
            }
            return
        }
        guard !starting else { return }
        starting = true
        let t0 = CACurrentMediaTime()
        queue.async {
            defer {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        starting = false
                        if !generation.withLock({ $0 == gen }) { reconcileRoute() }
                    }
                }
            }
            guard mayStart(gen) else { return }
            let e = AVAudioEngine()
            let fmt = e.outputNode.inputFormat(forBus: 0)
            var failure: String?
            if fmt.sampleRate > 0, fmt.channelCount > 0 {
                let src = AVAudioSourceNode(format: fmt) { silence, _, _, abl in
                    for b in UnsafeMutableAudioBufferListPointer(abl) { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
                    silence.pointee = true
                    return noErr
                }
                e.attach(src)
                e.connect(src, to: e.mainMixerNode, format: fmt)
                guard mayStart(gen) else { return }
                do { try e.start() } catch { failure = error.localizedDescription }
            } else { failure = "no-format" }
            let ms = Int((CACurrentMediaTime() - t0) * 1000)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard generation.withLock({ $0 == gen }), canRun, engine == nil else {
                        queue.async { e.stop() }
                        return
                    }
                    if let failure { DYLiveModel.log("DDKEEPALIVE start-fail \(failure)"); return }
                    attach(e, format: fmt, ms: ms)
                }
            }
        }
    }

    private static func attach(_ e: AVAudioEngine, format fmt: AVAudioFormat, ms: Int) {
        engine = e
        DYLiveModel.log("DDKEEPALIVE on rate=\(Int(fmt.sampleRate)) ch=\(fmt.channelCount) 输出=\(DDAudioSessionGate.routeName) start=\(ms)ms")
        let nc = NotificationCenter.default
        // 换耳机 / 来电打断后引擎会停：重新拉起（格式变化直接重建）
        observers = [
            nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: .main) { [weak e] _ in
                MainActor.assumeIsolated {
                    guard let e, engine === e else { return }
                    stop()
                    reconcileRoute()
                }
            },
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
                let ended = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue
                MainActor.assumeIsolated { if ended { reconcileRoute() } }
            },
        ]
    }

    /// 交还音频会话时：停掉，且回前台不自动拉起（等下一次起播再开）
    static func release() { wanted = false; stop() }

    static func stop() {
        generation.withLock { $0 += 1 }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let e = engine { queue.async { e.stop() } }
        engine = nil
    }
}

/// 音频会话只激活一次：每次滑动都同步调 setCategory/setActive(true) 会在主线程阻塞几到几十毫秒
@MainActor
enum DDAudioSessionGate {
    private static var active = false
    static func ensureActive() {
        let s = AVAudioSession.sharedInstance()
        if active, s.category == .playback { return }
        try? s.setCategory(.playback, options: DYLaunchMute.sessionOptions)
        try? s.setActive(true)
        active = true
        DDAudioKeepAlive.start()
    }
    /// 不看缓存标记，直接再激活一次（便宜）。VLC 停播时会把音频会话关掉（setActive:NO），
    /// 推荐里刷过直播卡后，下一条缓冲满了 rate=0 不动）。
    static func forceActive() {
        active = false
        ensureActive()
    }
    /// 被打断 / 切后台后要重新激活
    static func invalidate() { active = false }
    /// VLC（推荐里的直播卡）停播是异步的，停完会把整个 App 的音频会话关掉——这时下一条短视频
    /// 往往已经开播了，会被系统直接暂停。
    /// 直播卡停播后连续几次发这个通知，当前短视频若被意外停住就重新激活会话接着播。
    static let lostNotification = Notification.Name("DDAudioSessionMaybeLost")
    private static var lostAt = Date.distantPast
    /// 直播卡刚停（4 秒内）：这段时间里短视频被停住，基本都是 VLC 关会话导致的
    static var recentlyLost: Bool { Date().timeIntervalSince(lostAt) < 4 }
    /// 当前音频输出（扬声器 / 蓝牙耳机 …），排查「直播后滑走卡一下」时对照用
    static var routeName: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portType.rawValue)" }.joined(separator: "+")
    }
    /// 直播卡停播：只观察，会话真被关了才补救。
    /// 以前不管关没关，3.5 秒里连发 12 次「会话可能丢了」并把激活标记作废 → 新页每次起播都重做一遍
    /// setCategory/setActive，还被 resumeIfStolen 反复去踢（新页刚拿到出声权，旧页的停播在干扰它）。
    /// 现在 DDAudioSessionGuard 前台一律拦第三方关闭；只有第三方关闭真的放行了（passedForeign 涨了）才发通知。
    static func noteVLCStopping() {
        let base = DDAudioSessionGuard.passedForeign, blocked0 = DDAudioSessionGuard.blocked
        DYLiveModel.log("DDROUTE 直播卡停播 输出=\(routeName) floor=\(DDAudioFloor.owner?.suffix(6) ?? "-") ep=\(DDAudioFloor.epoch)")
        for delay in [0.15, 0.3, 0.6, 1.0, 1.6, 2.5, 3.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if DDAudioSessionGuard.blocked != blocked0 {
                    DYLiveModel.log("DDROUTE 停播关会话已拦下 +\(Int(delay * 1000))ms floor=\(DDAudioFloor.owner?.suffix(6) ?? "-")")
                }
                guard DDAudioSessionGuard.passedForeign != base else { return }
                lostAt = Date()
                invalidate()
                DYLiveModel.log("DDROUTE 停播真的关掉了会话 +\(Int(delay * 1000))ms → 补救当前出声页 floor=\(DDAudioFloor.owner?.suffix(6) ?? "-")")
                NotificationCenter.default.post(name: lostNotification, object: nil)
            }
        }
    }
}


import MachO
/// 内存/播放器数打点：判断「同时暖 N 个播放器」到底吃多少内存
/// 进程线程数守卫。
/// 每 30 秒采一次；过了 300 就算「有压力」——收掉预热、不再预热直播，只留正在看的这条。
enum DYThreadGuard {
    static let limit = 300
    nonisolated(unsafe) private(set) static var last = 0
    static var pressured: Bool { last >= limit }
    @discardableResult
    static func sample() -> Int {
        var list: thread_act_array_t?
        var n: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list else { return last }
        for i in 0..<Int(n) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(n) * MemoryLayout<thread_act_t>.stride))
        last = Int(n)
        return last
    }
}

enum DYMemoryProbe {
    static var footprintMB: Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<Int32>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1024 / 1024
    }
}
