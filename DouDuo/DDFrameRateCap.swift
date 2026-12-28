import QuartzCore
import Foundation

/// 「省电帧率」：开了以后，抖多自己驱动的逐帧动画（划视频松手后的收尾滑动、自动连播上滑）最多 60 帧。
/// 手指按住拖动时的帧率由系统决定，这里管不到；视频本身大多 30 帧，60 帧播放不受影响。
enum DDFrameRateCap {
    static let key = "douduo_cap60_v1"
    static var on: Bool { UserDefaults.standard.bool(forKey: key) }

    /// 动画用：开了省电帧率就限 60，没开不设（跟屏幕走，ProMotion 上 120）
    static func apply(to link: CADisplayLink) {
        if on { link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60) }
    }

    /// 诊断探针用：只量间隔、不画东西，没必要把屏幕拉到 120Hz
    static let probe = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)

    /// 逐帧诊断探针（滑动 / 长按加速 / 长帧 marks）在正式包默认关闭：
    /// 每次滑动和长按都会多起一条 60Hz CADisplayLink，长帧时还会在主线程过滤 marks 并写诊断日志，
    /// 跟播放争主线程。仅在 DEBUG 或启动环境变量 DOUDUO_PROBE=1 时启用。
    static let liveProbes: Bool = {
        #if DEBUG
        return true
        #else
        return ProcessInfo.processInfo.environment["DOUDUO_PROBE"] == "1"
        #endif
    }()
}
