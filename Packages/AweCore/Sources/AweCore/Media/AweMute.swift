// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Foundation

/// 「打开时默认静音」：与 DouDuo 主线同一套逻辑。
/// 开着时每次启动把全局静音打开，音频会话带「与其他 App 混音」不打断正在放的音乐；
/// 按音量 + / − 解除静音，取消静音后恢复独占声音。
public enum AweMute {
    public static let launchKey = "douyin_launch_muted_v1"
    public static let mutedKey = "douyin_muted_v1"

    public static var isMuted: Bool { UserDefaults.standard.bool(forKey: mutedKey) }

    /// 静音时音频会话带「与其他 App 混音」：不打断用户自己在放的音乐；取消静音恢复独占
    public static var sessionOptions: AVAudioSession.CategoryOptions {
        isMuted ? [.mixWithOthers] : []
    }

    nonisolated(unsafe) private static var applied = false
    nonisolated(unsafe) private static var lastMuted: Bool?
    nonisolated(unsafe) private static var observer: NSObjectProtocol?
    nonisolated(unsafe) private static var volumeObserver: NSKeyValueObservation?
    nonisolated(unsafe) private static var routeObserver: NSObjectProtocol?
    nonisolated(unsafe) private static var lastRouteChange = Date.distantPast

    public static func setMuted(_ on: Bool) { UserDefaults.standard.set(on, forKey: mutedKey) }

    public static func apply() {
        guard !applied else { return }
        applied = true
        let d = UserDefaults.standard
        if d.bool(forKey: launchKey) { d.set(true, forKey: mutedKey) }
        lastMuted = d.bool(forKey: mutedKey)
        // 静音开关一变就重设会话类别（静音→混音不打断别的 App；取消静音→恢复正常出声）
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            let now = UserDefaults.standard.bool(forKey: mutedKey)
            guard now != lastMuted else { return }
            lastMuted = now
            let s = AVAudioSession.sharedInstance()
            try? s.setCategory(.playback, mode: .moviePlayback, options: sessionOptions)
            if !now { try? s.setActive(true) }
        }
        watchVolumeKeys()
    }

    /// 默认静音开着时，按音量 + / − 就解除静音。
    /// 系统音量变化来自音量键；耳机插拔等换路由也会让 outputVolume 跳变，路由刚变化的 0.6 秒内不算。
    private static func watchVolumeKeys() {
        guard volumeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { _ in
            lastRouteChange = Date()
        }
        volumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.old, .new]) { _, change in
            guard let old = change.oldValue, let new = change.newValue, abs(old - new) > 0.001 else { return }
            DispatchQueue.main.async {
                guard Date().timeIntervalSince(lastRouteChange) > 0.6 else { return }
                let d = UserDefaults.standard
                guard d.bool(forKey: launchKey), d.bool(forKey: mutedKey) else { return }
                d.set(false, forKey: mutedKey)
            }
        }
    }
}
