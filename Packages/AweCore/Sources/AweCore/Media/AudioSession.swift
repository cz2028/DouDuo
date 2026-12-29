// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation

/// 整个 App 的声音都按「放视频」来：静音键不管，默认静音时用混音不打断别的 App 音乐
enum AudioSession {
    private static let once: Void = {
        #if os(iOS)
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .moviePlayback, options: AweMute.sessionOptions)
        try? s.setActive(true)
        #endif
    }()

    /// 第一次调用会等它设好
    static func activate() { _ = once }

    /// 被电话之类的打断以后要重新打开
    static func reactivate() {
        activate()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }
}
