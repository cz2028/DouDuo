// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// 推荐视频时效：默认不限，用户可在设置里选只刷 N 天内发布的作品
public enum AweFeedFreshness {
    public static let key = "douyin_feed_max_age_days_v1"
    public static let options = [0, 3, 7, 30, 90]

    public static var days: Int {
        let v = UserDefaults.standard.integer(forKey: key)
        return options.contains(v) ? v : 0
    }

    public static var maxAge: TimeInterval? {
        let d = days
        return d > 0 ? TimeInterval(d) * 86_400 : nil
    }

    /// 直播卡与拿不到发布时间的作品不按时效剔除，避免误杀实时内容
    public static func isFresh(_ post: Post, now: Date = Date()) -> Bool {
        guard let maxAge, let published = post.published else { return true }
        return now.timeIntervalSince(published) <= maxAge
    }
}
