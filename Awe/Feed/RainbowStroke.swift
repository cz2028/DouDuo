// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import SwiftUI
import UIKit

/// 底部玻璃胶囊外圈的彩虹进度反光。只订阅播放时钟，不触发玻璃胶囊本身重绘。
/// 左端沿上弧向右、右端沿下弧向左同时推进，满进度时两股首尾相连成一整圈。
struct AweRainbowCapsule: View {
    let clock: PlaybackClock
    let scrub: Double?
    let active: Bool

    var body: some View {
        let total = clock.duration
        let fraction = active && total > 0 ? min(max((scrub ?? clock.time) / total, 0), 1) : 0
        AweRainbowCapsuleViewRepresentable(fraction: fraction, seeking: scrub != nil)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct AweRainbowCapsuleViewRepresentable: UIViewRepresentable {
    let fraction: Double
    let seeking: Bool

    func makeUIView(context: Context) -> AweRainbowCapsuleView { AweRainbowCapsuleView() }
    func updateUIView(_ v: AweRainbowCapsuleView, context: Context) {
        v.setSeeking(seeking)
        v.set(fraction)
    }
}

/// 玻璃边彩虹反光进度：很细、很淡的角向彩虹（低饱和，缓慢流转）+ 一层极淡的柔光；
/// 底下一圈几乎看不见的白色描边当玻璃边。
/// 两股共用一条闭合路径：2 组 conic 渐变 + 2 个 mask，柔光改用纯色粗描边，减少每帧合成层数。
final class AweRainbowCapsuleView: UIView {
    private struct StrokeLayer {
        let box: CALayer
        let gradient: CAGradientLayer
        let mask: CAShapeLayer
        let glow: CAShapeLayer
        /// 在闭合路径上的起点比例：上股 0（左中点），下股 0.5（右中点）
        let startFraction: CGFloat
    }
    private let track = CAShapeLayer()
    private var strokes: [StrokeLayer] = []
    private var last: Double = -1
    private var cachedBounds: CGRect = .zero
    private var lineWidth: CGFloat = 1.2
    private var progressScale: CGFloat = 1.5
    private var lineOpacity: Float = 0.52
    private var glowOpacity: Float = 0.14
    private var baseWidth: CGFloat = 1.2

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        track.fillColor = UIColor.clear.cgColor
        track.strokeColor = UIColor.white.withAlphaComponent(0.07).cgColor
        layer.addSublayer(track)
        let hues: [CGFloat] = [0.0, 0.08, 0.15, 0.33, 0.5, 0.6, 0.75, 0.88, 1.0]
        let colors = hues.map { UIColor(hue: $0.truncatingRemainder(dividingBy: 1), saturation: 0.45, brightness: 1, alpha: 1).cgColor }
        var made: [StrokeLayer] = []
        for start in [CGFloat(0), CGFloat(0.5)] {
            let box = CALayer(), gradient = CAGradientLayer(), mask = CAShapeLayer(), glow = CAShapeLayer()
            gradient.type = .conic
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
            gradient.colors = colors
            box.addSublayer(gradient)
            box.opacity = lineOpacity
            mask.fillColor = UIColor.clear.cgColor
            mask.strokeColor = UIColor.black.cgColor
            mask.lineCap = .round
            mask.strokeStart = start
            mask.strokeEnd = start
            box.mask = mask

            glow.fillColor = UIColor.clear.cgColor
            glow.strokeColor = UIColor.white.cgColor
            glow.lineCap = .round
            glow.strokeStart = start
            glow.strokeEnd = start
            glow.opacity = glowOpacity

            layer.addSublayer(glow)
            layer.addSublayer(box)
            made.append(StrokeLayer(box: box, gradient: gradient, mask: mask, glow: glow, startFraction: start))
        }
        strokes = made
    }
    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        spin()
    }

    /// 彩虹缓慢转圈：进度头的颜色一直在变，像流光。开了「减弱动态效果」就不转。
    private func spin() {
        guard window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.fromValue = 0
        a.toValue = 2 * Double.pi
        a.duration = 8
        a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        for s in strokes where s.gradient.animation(forKey: "spin") == nil {
            s.gradient.add(a, forKey: "spin")
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds != cachedBounds else { return }
        cachedBounds = bounds
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let progressWidth = lineWidth * progressScale
        let inset = bounds.insetBy(dx: progressWidth / 2, dy: progressWidth / 2)
        let path = Self.capsulePath(inset)
        let side = hypot(bounds.width, bounds.height) + 24
        let square = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        track.frame = bounds; track.path = path; track.lineWidth = lineWidth
        for s in strokes {
            s.box.frame = bounds
            s.gradient.frame = square
            s.mask.frame = bounds
            s.mask.path = path
            s.mask.lineWidth = progressWidth
            s.glow.frame = bounds
            s.glow.path = path
            s.glow.lineWidth = lineWidth * 3.5
        }
        CATransaction.commit()
        spin()
    }

    /// 完整闭合胶囊路径：从左中点出发，先沿上半圈到右中点（前半 0~0.5），
    /// 再沿下半圈回左中点（后半 0.5~1）。两股各占一半周长、方向相反，进度满即闭合。
    static func capsulePath(_ r: CGRect) -> CGPath {
        let radius = min(r.width, r.height) / 2
        let p = UIBezierPath()
        p.move(to: CGPoint(x: r.minX, y: r.midY))
        if r.width > r.height {
            p.addArc(withCenter: CGPoint(x: r.minX + radius, y: r.midY), radius: radius,
                     startAngle: .pi, endAngle: 1.5 * .pi, clockwise: true)
            p.addLine(to: CGPoint(x: r.maxX - radius, y: r.minY))
            p.addArc(withCenter: CGPoint(x: r.maxX - radius, y: r.midY), radius: radius,
                     startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            p.addArc(withCenter: CGPoint(x: r.maxX - radius, y: r.midY), radius: radius,
                     startAngle: 0, endAngle: .pi / 2, clockwise: true)
            p.addLine(to: CGPoint(x: r.minX + radius, y: r.maxY))
            p.addArc(withCenter: CGPoint(x: r.minX + radius, y: r.midY), radius: radius,
                     startAngle: .pi / 2, endAngle: .pi, clockwise: true)
        } else {
            p.addArc(withCenter: CGPoint(x: r.midX, y: r.midY), radius: radius,
                     startAngle: .pi, endAngle: 0, clockwise: true)
            p.addArc(withCenter: CGPoint(x: r.midX, y: r.midY), radius: radius,
                     startAngle: 0, endAngle: .pi, clockwise: true)
        }
        p.close()
        return p.cgPath
    }

    /// 拖动进度时稍粗稍亮，方便看清位置；松手回到淡淡的反光
    func setSeeking(_ on: Bool) {
        let w: CGFloat = on ? max(2.5, baseWidth + 1) : baseWidth
        guard w != lineWidth else { return }
        lineWidth = w
        for s in strokes {
            s.box.opacity = on ? max(0.9, lineOpacity) : lineOpacity
            s.glow.opacity = on ? max(0.35, glowOpacity) : glowOpacity
        }
        cachedBounds = .zero
        setNeedsLayout()
    }

    func set(_ f: Double) {
        let v = CGFloat(max(0, min(1, f)))
        guard Double(v) != last else { return }
        let back = last >= 0 && Double(v) < last
        last = Double(v)
        CATransaction.begin()
        if back { CATransaction.setDisableActions(true) }
        else { CATransaction.setAnimationDuration(0.25); CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear)) }
        // 上股 [0, 0.5v] 从左往上，下股 [0.5, 0.5+0.5v] 从右往下，v=1 时刚好铺满整圈
        for s in strokes {
            let end = s.startFraction + 0.5 * v
            s.mask.strokeEnd = end
            s.glow.strokeEnd = end
        }
        CATransaction.commit()
    }
}
