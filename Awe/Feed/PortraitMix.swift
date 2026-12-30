// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import Foundation

/// 推荐流的竖屏穿插候选池，规则与主线一致：
/// 100% 竖屏 / 70% 竖屏 / 抖音推荐顺序三档；同方向内保持推荐原顺序，
/// 暂时没排进去的留在池里，按原顺序等后续补位。
@MainActor
final class PortraitMixQueue {
    private var pending: [Post] = []
    private var credit: Double
    private static let poolCap = 80

    init() { credit = 1 - (AwePortraitMix.current.targetRatio ?? 0.7) }

    static func isPortrait(_ p: Post) -> Bool { p.isGallery || p.aspect < 1 }

    private var ratio: Double? { AwePortraitMix.current.targetRatio }

    /// 新拉到的作品先入池，再按当前比例取最多 limit 条
    func enqueue(_ incoming: [Post], limit: Int = 10, relaxed: Bool = false) -> [Post] {
        pending.append(contentsOf: incoming)
        trim()
        return take(limit, relaxed: relaxed)
    }

    /// 从候选池取最多 n 条；relaxed = 比例凑不齐时照原顺序放，别让列表断粮
    func take(_ n: Int, relaxed: Bool = false) -> [Post] {
        guard let r = ratio else {
            let k = min(n, pending.count)
            let out = Array(pending.prefix(k))
            pending.removeFirst(k)
            return out
        }
        var out: [Post] = []
        while out.count < n, !pending.isEmpty {
            let wantPortrait = credit + r >= 1 - 1e-9
            let idx = relaxed ? 0 : pending.firstIndex { Self.isPortrait($0) == wantPortrait }
            guard let i = idx else { break }
            let p = pending.remove(at: i)
            out.append(p)
            credit = min(max(credit + r - (Self.isPortrait(p) ? 1 : 0), -1), 1)
        }
        return out
    }

    /// 设置切换时重排当前条之后的作品，当前这条不动、不打断播放
    func remix(_ upcoming: [Post]) -> [Post] {
        pending = upcoming + pending
        credit = 1 - (ratio ?? 0.7)
        trim()
        return take(max(upcoming.count, 6))
    }

    /// 关掉「推荐里插入直播间」时清掉池里留着的直播卡
    func removeLives() {
        pending.removeAll { $0.live != nil }
    }

    /// 改了「推荐视频时效」时清掉池里过期作品
    func removeStale() {
        pending.removeAll { !AweFeedFreshness.isFresh($0) }
    }

    private func trim() {
        while pending.count > Self.poolCap { pending.removeFirst() }
    }
}
