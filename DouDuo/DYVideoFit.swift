import CoreGraphics
import Foundation
import SwiftUI

/// 铺满宽度。默认仍然打开：视频和屏幕同向时 Aspect Fill，异向时保持 Aspect Fit。
/// 播放容器始终铺满屏幕；关掉铺满后，内容缩小，四周露出已有的环境光。
enum DYVideoFit {
    /// v2：老板 2026-11-27 要抖音同款「铺满到状态栏」。老版本默认被手动切到「完整画面」存了下来，
    /// 换 key 让所有人重新吃到 defaultFillWidth=true（铺满）。用户仍可用右侧栏按钮一键切回完整画面。
    static let preferenceKey = "douyin_autofit_v2"
    static let title = "铺满宽度"
    static let moreIdentifier = "douyin.quick.fit"
    /// 与原来的 @AppStorage 默认值一致。本热修不改默认缩放策略。
    static let defaultFillWidth = true
    /// 松手后临时捏合缩放必须回到 1，模式只由 fillWidth 决定。
    static let releasedScale: CGFloat = 1
    static let pinchFitBelow: CGFloat = 0.94
    static let pinchFillAbove: CGFloat = 1.06

    enum Surface: Equatable {
        /// 默认 / 简洁 / 极简，以及从作者、搜索、消息点开的列表播放器。
        case upstreamMore
        /// 经典模式顶栏「更多」。
        case classicMore
        /// 经典模式长按打开的视频设置。
        case classicOptions
        /// 全局设置页不重复放播放页开关。
        case settings
    }

    enum Presentation: Equatable {
        case aspectFill
        case aspectFit
    }

    static func showsLabeledControl(on surface: Surface) -> Bool {
        switch surface {
        // 维护者定：默认/简洁/极简右侧按钮栏「收藏」下面已有铺满按钮，「更多」里不再重复；
        // 只有经典模式（顶栏更多 + 长按面板）放这个开关
        case .classicMore, .classicOptions: true
        case .upstreamMore, .settings: false
        }
    }

    /// `duoClassic` 走顶栏更多；其余界面模式走播放页更多。
    static func moreSurface(for chromeMode: String) -> Surface {
        chromeMode == "duoClassic" ? .classicMore : .upstreamMore
    }

    static func storedFillWidth(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: preferenceKey) != nil else { return defaultFillWidth }
        return defaults.bool(forKey: preferenceKey)
    }

    static func setFillWidth(_ fill: Bool, in defaults: UserDefaults) {
        defaults.set(fill, forKey: preferenceKey)
    }

    /// 捏合收拢提交完整画面，捏开展开提交铺满。死区内返回 nil，不改偏好。
    static func pinchCommit(magnitude: CGFloat) -> Bool? {
        if magnitude < pinchFitBelow { return false }
        if magnitude > pinchFillAbove { return true }
        return nil
    }

    /// 只有正常结束的捏合才通知页面。取消或失败不写偏好。
    static func applyPinchEnd(magnitude: CGFloat, endedNormally: Bool, notify: ((Bool) -> Void)?) {
        guard endedNormally, let fill = pinchCommit(magnitude: magnitude) else { return }
        notify?(fill)
    }

    static func sameOrientation(videoAspect: Double, screenAspect: Double) -> Bool {
        (videoAspect < 1) == (screenAspect < 1)
    }

    /// 抖音同款比例判断（老板 12-01）：按视频与屏幕的实际比例决定铺满还是完整。
    /// - 同向且视频比例 >= 屏幕比例（视频相对更宽/相当）→ aspectFill：只裁左右两侧边缘、
    ///   主体（人脸/字幕）不裁，画面铺到状态栏、顶部透明。这就是官方对比例刚好/偏大视频的效果。
    /// - 视频比屏幕更瘦长，或横屏视频竖着看（异向）→ aspectFit：保持完整画面，避免裁掉上下主体。
    static func presentation(fillWidth: Bool, videoAspect: Double, screenAspect: Double) -> Presentation {
        guard fillWidth, videoAspect > 0, screenAspect > 0 else { return .aspectFit }
        guard sameOrientation(videoAspect: videoAspect, screenAspect: screenAspect) else { return .aspectFit }
        return videoAspect >= screenAspect ? .aspectFill : .aspectFit
    }

    /// 全屏容器不变。Fit 时返回居中内容尺寸，短边留给环境光。
    static func contentSize(container: CGSize, videoAspect: Double, fillWidth: Bool) -> CGSize {
        guard container.width > 1, container.height > 1 else { return container }
        let screenAspect = container.width / container.height
        let aspect = videoAspect > 0 ? videoAspect : screenAspect
        guard presentation(fillWidth: fillWidth, videoAspect: aspect, screenAspect: screenAspect) == .aspectFit else {
            return container
        }
        if aspect > screenAspect {
            return CGSize(width: container.width, height: container.width / aspect)
        }
        return CGSize(width: container.height * aspect, height: container.height)
    }

    /// Keep the pager and player at their original size while moving the rendered image.
    static func commentPlacement(viewport: CGRect, fitted: CGSize, target: CGRect?) -> (scale: CGFloat, offset: CGSize) {
        guard let target, fitted.width > 0, fitted.height > 0 else { return (1, .zero) }
        let scale = min(1, target.width / fitted.width, target.height / fitted.height)
        let centerY = target.minY + fitted.height * scale / 2
        return (scale, CGSize(width: target.midX - viewport.midX, height: centerY - viewport.midY))
    }

    /// VLC 先按等比 fit 画，再只在需要铺满时放大。Fit 的倍数是 1。
    static func vlcScale(fillWidth: Bool, videoAspect: Double, screenAspect: Double) -> CGFloat {
        guard videoAspect > 0, screenAspect > 0 else { return 1 }
        guard presentation(fillWidth: fillWidth, videoAspect: videoAspect, screenAspect: screenAspect) == .aspectFill else { return 1 }
        return CGFloat(max(screenAspect / videoAspect, videoAspect / screenAspect))
    }

    /// 推荐流按横屏还是竖屏选片（老板 2026-11-17）：半折叠时横竖反过来。
    /// 竖拿半折（视频在上半块，是横的）→ 横屏；横拿半折（视频在左半块，是竖的）→ 竖屏；没半折看窗口宽高。
    static func feedPlaysLandscape(window: CGSize, halfFolded: Bool) -> Bool {
        let landscapeWindow = window.width > window.height
        return halfFolded ? !landscapeWindow : landscapeWindow
    }
}

/// 完整画面模式上下留边的「玻璃」效果。
/// 老板 12-04：不再用「第二份播放器画面 + 实时高斯模糊」实现——那一层是整屏逐帧重算，
/// 是持续发热的主因。改成一层纯色玻璃渐变：不挂播放器、不采样帧、不跑高斯，成本≈0。
/// 只在非铺满 + 当前页启用；默认铺满模式完全不建这层。
enum DYGlassLetterbox {
    static let key = "douyin_glass_letterbox_v1"
    static let defaultValue = true
}

/// 留边玻璃：白色半透明渐变叠在纯黑底上，视觉是磨砂白玻璃。
/// 用渐变而不是单色，是为了让上下两端有一点光晕过渡，不至于像一块死板的灰条。
struct DYGlassLetterboxSurface: View {
    /// 0…1（来自「上下留边透明度」）。字段不叫 opacity：会和 View.opacity(_:) 修饰符撞名
    let level: Double
    private var k: Double { max(0, min(1, level)) }
    var body: some View {
        LinearGradient(
            stops: [
                .init(color: Color.white.opacity(0.22 * k), location: 0.00),
                .init(color: Color.white.opacity(0.13 * k), location: 0.18),
                .init(color: Color.white.opacity(0.09 * k), location: 0.50),
                .init(color: Color.white.opacity(0.13 * k), location: 0.82),
                .init(color: Color.white.opacity(0.22 * k), location: 1.00),
            ],
            startPoint: .top, endPoint: .bottom
        )
    }
}

/// 横屏视频满屏播放（老板 12-03）：横屏视频竖屏看时强制等比铺满整屏、不留黑边。
/// 代价是左右裁切较多（横屏塞竖屏），默认关；只对横屏视频生效，竖屏视频行为不变。
enum DYLandscapeFill {
    static let key = "douyin_landscape_fill_v1"
    static let defaultValue = false
}

/// 上下留边透明度（老板 12-01：把已失效的评论透明度滑块挪到这里）。
/// 100% = 玻璃浓度最高；0% = 完全透出背后的纯黑（接近无留边装饰）。
enum DYLetterboxOpacity {
    static let key = "douyin_letterbox_opacity_v1"
    static let defaultValue: Double = 1.0
}
