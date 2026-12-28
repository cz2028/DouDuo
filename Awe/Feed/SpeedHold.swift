// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import SwiftUI

/// 看视频时长按画面：弹出默认 8 档倍速菜单（与主线的倍速逻辑一致）。
/// 倍速按钮点击则按自定义档位循环；最后点的那个优先级最高。
/// 识别器装在整个画面外层，压在文案或玻璃条上也算。
struct SpeedHold: UIGestureRecognizerRepresentable {
    let pool: PlayerPool
    let onMenu: () -> Void
    let allows: () -> Bool

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let g = UILongPressGestureRecognizer()
        g.minimumPressDuration = 0.35
        g.cancelsTouchesInView = false
        return g
    }

    func handleUIGestureRecognizerAction(_ g: UILongPressGestureRecognizer, context: Context) {
        guard g.state == .began, allows() else { return }
        onMenu()
    }
}

extension Float {
    /// 2× / 1.25×
    var speed: String { "\(Double(self).formatted(.number.precision(.fractionLength(0...2))))×" }
}
