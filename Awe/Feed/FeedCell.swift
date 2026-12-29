// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import CoreImage
import SwiftUI

/// 一页：只有画面（或图集）和它后面那层颜色
final class FeedCell: UICollectionViewCell {
    let video = VideoView()
    let danmaku = DanmakuView()
    private let cover = UIImageView()
    /// 裁切和圆角在 card 上，画面放在 canvas 里只做缩放：播放层改尺寸时内容会直接跳到终点，缩放不会
    private let card = UIView()
    private let canvas = UIView()
    /// 双指放大的是这一层，画面和图集都在里面
    private let zoomer = UIView()
    private let ambient = AmbientView()
    let gallery = GalleryView()
    private let pauseMark = UIImageView(image: UIImage(systemName: "play.fill"))
    private(set) var post: Post?

    /// 底部被评论面板占掉的高度
    var obstruction: CGFloat = 0 { didSet { if obstruction != oldValue { setNeedsLayout() } } }
    /// 左边停着评论面板时，它的右沿在哪。没有就是 0
    var dock: CGFloat = 0 { didSet { if dock != oldValue { setNeedsLayout() } } }
    /// 面板开着时点一下就是关面板，不用等是不是双击
    var closesOnTap = false { didSet { double.isEnabled = !closesOnTap; poke.isEnabled = !closesOnTap } }
    /// 只用来让单击等一等，看是不是在戳
    private let double = UITapGestureRecognizer()
    private let poke = PokeRecognizer()
    /// 系统栏占掉的边。Duo 外屏上状态栏和标签栏都竖在右边
    var safe = UIEdgeInsets.zero { didSet { if safe != oldValue { setNeedsLayout() } } }
    /// safe.right 里属于系统栏的部分，其余是停在旁边的面板
    var systemRight: CGFloat = 0 { didSet { if systemRight != oldValue { setNeedsLayout() } } }

    var onTap: ((CGPoint) -> Void)?
    var onDoubleTap: ((CGPoint) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = AmbientView.base
        contentView.clipsToBounds = true
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        card.clipsToBounds = true
        card.isUserInteractionEnabled = false
        [cover, video].forEach(canvas.addSubview)
        card.addSubview(canvas)
        [card, gallery].forEach(zoomer.addSubview)
        [ambient, zoomer, danmaku, pauseMark].forEach(contentView.addSubview)
        video.isUserInteractionEnabled = false
        pauseMark.tintColor = .white.withAlphaComponent(0.85)
        pauseMark.preferredSymbolConfiguration = .init(pointSize: 54, weight: .semibold)
        pauseMark.alpha = 0

        double.numberOfTapsRequired = 2
        poke.onPoke = { [weak self] at in self.map { $0.onDoubleTap?($0.convert(at, from: nil)) } }
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped))
        single.require(toFail: double)
        pinch.addTarget(self, action: #selector(pinched))
        drag.addTarget(self, action: #selector(dragged))
        drag.isEnabled = false
        for g in [pinch, drag] { g.delegate = self }
        [double, single, poke, pinch, drag].forEach(contentView.addGestureRecognizer)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped(_ g: UITapGestureRecognizer) { if closesOnTap || !poke.isBusy { onTap?(g.location(in: self)) } }

    func configure(_ p: Post) {
        guard post?.id != p.id else { return }
        post = p
        unzoom(animated: false)
        video.show(nil)
        cover.load(p.isGallery ? nil : p.live?.cover ?? p.cover, pixels: 1280)
        ambient.show(p.poster)
        gallery.isHidden = !p.isGallery
        gallery.show(p.isGallery ? p : nil)
        video.isHidden = p.isGallery
        danmaku.isHidden = p.isGallery || p.live != nil
        setPaused(false, animated: false)
        setNeedsLayout()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        post = nil
        obstruction = 0
        dock = 0
        video.show(nil)
        gallery.show(nil)
    }

    func setPaused(_ on: Bool, animated: Bool = true) {
        let change = {
            self.pauseMark.alpha = on ? 1 : 0
            self.pauseMark.transform = on ? .identity : CGAffineTransform(scaleX: 1.3, y: 1.3)
        }
        animated ? UIView.animate(springDuration: 0.25, bounce: 0.2, animations: change) : change()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ambient.frame = bounds
        zoomer.bounds = bounds
        zoomer.center = CGPoint(x: bounds.midX, y: bounds.midY)
        let stage = stageRect
        if post?.isGallery == true {
            gallery.frame = CGRect(x: 0, y: stage.minY, width: stage.width + systemRight, height: stage.height)
            gallery.place = { [weak self] aspect in
                self.map { $0.mediaRect(aspect, in: CGRect(origin: .zero, size: stage.size)) } ?? .zero
            }
        }
        let r = mediaRect(CGFloat(post?.aspect ?? 0.5625), in: stage)
        card.frame = r
        let a = CGFloat(post?.aspect ?? 0.5625)
        func fill(_ s: CGSize) -> CGSize { a > s.width / max(s.height, 1) ? CGSize(width: s.height * a, height: s.height) : CGSize(width: s.width, height: s.width / a) }
        // 画布一直是没有面板时的大小。正在转屏、折叠的动画里先不改它，只缩放，画面才会跟着一起变
        let full = fill(post.map { Self.mediaSize($0, in: bounds.size, strip: systemRight) } ?? bounds.size)
        let isSameShape = canvas.bounds.height > 0 && abs(canvas.bounds.width / canvas.bounds.height - a) < 0.01
        if canvas.bounds.size != full, !isSameShape || UIView.inheritedAnimationDuration == 0 {
            canvas.bounds.size = full
            cover.frame = canvas.bounds
            video.frame = canvas.bounds
            video.gravity = .resizeAspectFill
        }
        canvas.center = CGPoint(x: r.width / 2, y: r.height / 2)
        let k = fill(r.size).width / max(canvas.bounds.width, 1)
        canvas.transform = CGAffineTransform(scaleX: k, y: k)
        // 横屏视频竖着看，画面上面空着一块：弹幕一半飞在空处，一半飞在画面上
        let top = safe.top + 4, spans = r.minY - top > 40 && r.width > r.height
        // 时间和按钮那一栏只到 320 左右，弹幕不从它后面过；整个在它下面就不用让
        let clear = (spans ? r.minY - 100 : r.minY) > 320 ? r.width : min(r.width, bounds.width - systemRight - r.minX)
        danmaku.frame = CGRect(x: r.minX, y: spans ? 0 : r.minY, width: clear, height: spans ? r.maxY : r.height)
        danmaku.edge = spans ? r.minY : nil
        danmaku.topInset = (spans ? top : max(top - r.minY, 10)) + topGap
        danmaku.fades = clear < r.width - 1
        // 面板打开后画面很窄，弹幕只会挡住它
        danmaku.alpha = r.width < 240 || isClean ? 0 : 1
        pauseMark.sizeToFit()
        pauseMark.center = CGPoint(x: dock > 0 && post?.isGallery == false ? r.midX : stage.midX, y: stage.midY)
    }

    // MARK: 放大

    /// 清屏了。没清屏时放大，松手会弹回来；清屏里放大就停在那儿，可以拖着看
    var isClean = false {
        didSet {
            guard isClean != oldValue else { return }
            UIView.animate(withDuration: 0.2) { self.danmaku.alpha = self.isClean || self.card.frame.width < 240 ? 0 : 1 }
            if !isClean { unzoom() }
        }
    }
    var canZoom = true { didSet { pinch.isEnabled = canZoom } }
    /// 手指刚撑开
    var onSpread: (() -> Void)?
    /// 停在放大的样子了，或者回到原样了
    var onZoom: ((Bool) -> Void)?
    /// 清屏里往里捏，退出清屏
    var onExitClean: (() -> Void)?
    /// 顶部频道栏占的高度，弹幕往下让开
    var topGap: CGFloat = 0 { didSet { if topGap != oldValue { setNeedsLayout() } } }
    private let pinch = UIPinchGestureRecognizer(), drag = UIPanGestureRecognizer()
    private var scale: CGFloat = 1, shift = CGPoint.zero
    private var from: (scale: CGFloat, shift: CGPoint, at: CGPoint) = (1, .zero, .zero)
    private var stays = false
    /// 撑开震一下；弹回来，画面落回原处的那一刻再轻轻震一下
    private static let hit = UIImpactFeedbackGenerator(style: .medium), land = UIImpactFeedbackGenerator(style: .soft)
    private var landing: DispatchWorkItem?

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        let mid = CGPoint(x: bounds.midX, y: bounds.midY)
        switch g.state {
        case .began:
            from = (scale, shift, g.location(in: contentView))
            stays = isClean
            landing?.cancel()
            if !isClean { Self.hit.impactOccurred() }
            Self.land.prepare()
            onSpread?()
        case .changed:
            // 抬起一根手指时中点会跳
            guard g.numberOfTouches > 1 else { return }
            let now = g.location(in: contentView)
            scale = min(max(from.scale * g.scale, 0.8), 6)
            // 两指中间那一点一直跟着手
            let k = scale / from.scale
            shift = CGPoint(x: now.x - mid.x - (from.at.x - mid.x - from.shift.x) * k, y: now.y - mid.y - (from.at.y - mid.y - from.shift.y) * k)
            zoomer.transform = CGAffineTransform(translationX: shift.x, y: shift.y).scaledBy(x: scale, y: scale)
        case .ended, .cancelled, .failed:
            // 清屏里、没放大时往里捏一下 → 退出清屏（和左下角 ✕ 一样）
            if stays, from.scale <= 1.01, g.state == .ended, g.scale < 0.82 {
                scale = 1; shift = .zero
                UIView.animate(springDuration: 0.4, bounce: 0.1, options: [.allowUserInteraction, .beginFromCurrentState]) { self.zoomer.transform = .identity }
                drag.isEnabled = false
                Self.land.impactOccurred()
                onExitClean?()
            } else if stays, scale > 1.1 {
                rest(); drag.isEnabled = true; Self.land.impactOccurred(); onZoom?(true)
            } else {
                unzoom()
            }
        default: break
        }
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        let by = g.translation(in: contentView)
        switch g.state {
        case .began: from = (scale, shift, .zero)
        case .changed:
            shift = CGPoint(x: from.shift.x + by.x, y: from.shift.y + by.y)
            zoomer.transform = CGAffineTransform(translationX: shift.x, y: shift.y).scaledBy(x: scale, y: scale)
        case .ended, .cancelled:
            let v = g.velocity(in: contentView)
            shift.x += v.x * 0.12
            shift.y += v.y * 0.12
            rest()
        default: break
        }
    }

    /// 停下来：最多放大四倍，画面的边不能离开屏幕的边
    private func rest() {
        if scale > 4 { let k = 4 / scale; scale = 4; shift = CGPoint(x: shift.x * k, y: shift.y * k) }
        let r = post?.isGallery == true ? gallery.frame : card.frame
        func settle(_ s: CGFloat, _ low: CGFloat, _ high: CGFloat, _ size: CGFloat) -> CGFloat {
            // 画面两边放大以后在哪；比屏幕小就居中
            let a = (low - size / 2) * scale, b = (high - size / 2) * scale
            return b - a <= size ? -(a + b) / 2 : min(max(s, size / 2 - b), -size / 2 - a)
        }
        shift = CGPoint(x: settle(shift.x, r.minX, r.maxX, bounds.width), y: settle(shift.y, r.minY, r.maxY, bounds.height))
        UIView.animate(springDuration: 0.35, bounce: 0.05, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.zoomer.transform = CGAffineTransform(translationX: self.shift.x, y: self.shift.y).scaledBy(x: self.scale, y: self.scale)
        }
    }

    func unzoom(animated: Bool = true) {
        landing?.cancel()
        let moves = scale != 1
        scale = 1
        shift = .zero
        drag.isEnabled = false
        guard animated else { zoomer.transform = .identity; return }
        // 弹回来稍微过一点再停。第一次回到原大小在 0.22 秒，震动落在那一下
        UIView.animate(springDuration: 0.42, bounce: 0.3, options: [.allowUserInteraction, .beginFromCurrentState]) { self.zoomer.transform = .identity }
        if moves {
            let w = DispatchWorkItem { Self.land.impactOccurred() }
            landing = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: w)
        }
        onZoom?(false)
    }

    /// 能放画面的范围：让开右侧的系统竖排栏或旁边的面板，底下的面板拉起来时让到它上面
    private var stageRect: CGRect {
        let width = bounds.width - safe.right
        guard obstruction > 0 else { return CGRect(x: 0, y: 0, width: width, height: bounds.height) }
        let top = min(safe.top, obstruction)
        return CGRect(x: 0, y: top, width: width, height: max(bounds.height - obstruction - top, 120))
    }

    /// 比例不变，最多裁掉一成来铺满。
    /// strip 是右边系统竖排栏的宽度：先试着连它底下一起铺满，不行再铺满它左边；都不行就顶到边，不裁或者裁一成能差不多铺满才裁。
    static func mediaSize(_ post: Post, in box: CGSize, strip: CGFloat = 0, cropping: Bool = true) -> CGSize {
        // 每张图比例不一样，玻璃条不跟着变，一直按铺满算
        post.isGallery ? box : mediaSize(aspect: CGFloat(post.aspect), in: box, strip: strip, cropping: cropping)
    }

    static func mediaSize(aspect a: CGFloat, in box: CGSize, strip: CGFloat = 0, cropping: Bool = true) -> CGSize {
        let clear = CGSize(width: box.width - strip, height: box.height)
        guard clear.width > 0, box.height > 0, a > 0 else { return box }
        func fit(_ b: CGSize) -> CGSize { a > b.width / b.height ? CGSize(width: b.width, height: b.width / a) : CGSize(width: b.height * a, height: b.height) }
        guard cropping else { return fit(clear) }
        let limit: CGFloat = 1 / 0.9
        for b in [box, clear] {
            let s = fit(b)
            if max(b.width / s.width, b.height / s.height) <= limit { return b }
        }
        let whole = fit(box)
        let cut = CGSize(width: min(whole.width * limit, box.width), height: min(whole.height * limit, box.height))
        return cut.width * cut.height >= box.width * box.height * 0.85 ? cut : whole
    }

    /// 评论停在左边时，画面往右挪，能让开多少让多少，大小不变。
    /// 右边放得下就在剩下的地方居中，放不下就挪到贴住屏幕右边；横屏视频本来就占满，不动
    private func aside(_ x: CGFloat, _ width: CGFloat, in stage: CGRect) -> CGFloat {
        guard dock > 0, x < dock else { return x }
        let clear = stage.width - dock
        return max(x, width <= clear ? dock + (clear - width) / 2 : min(dock, stage.width + systemRight - width))
    }

    private func mediaRect(_ aspect: CGFloat, in stage: CGRect) -> CGRect {
        let size = Self.mediaSize(aspect: aspect, in: CGSize(width: stage.width + systemRight, height: stage.height), strip: systemRight, cropping: obstruction == 0)
        // 画面上下有留边时往上挪一点，不放正中间：上面留四成、下面留六成（给文案和玻璃条），和抖音一样
        let roomy = stage.height - size.height
        let mid = obstruction == 0 && roomy > 40 ? stage.minY + size.height / 2 + roomy * 0.4 : stage.midY
        // 比系统栏左边还宽的，按整块屏居中
        let midX = size.width > stage.width + 1 ? stage.midX + systemRight / 2 : stage.midX
        return CGRect(x: aside(midX - size.width / 2, size.width, in: stage), y: mid - size.height / 2, width: size.width, height: size.height)
    }
}

extension FeedCell: UIGestureRecognizerDelegate {
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        // 往外放大、已放大后继续调、或清屏里往里捏（退出清屏）才接；普通状态往里捏是系统的「缩回首页」，不抢
        (g as? UIPinchGestureRecognizer).map { $0.scale > 1 || drag.isEnabled || (isClean && $0.scale < 1) } ?? true
    }
}
