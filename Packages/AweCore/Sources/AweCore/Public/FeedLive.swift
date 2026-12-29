// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// 「推荐里插入直播间」开关：与主线同 key（douyin_feed_live_v1）、默认开启
public enum AweFeedLive {
    public static let key = "douyin_feed_live_v1"

    public static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }
}
