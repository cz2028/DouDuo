// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import AweCore
import SwiftUI
import UIKit

/// 上下翻页。滚动、减速、回弹全是系统的 UICollectionView，自己只管「现在是哪一条」。
struct FeedPager: UIViewControllerRepresentable {
    let model: FeedModel
    /// 正看着的才播、才算看过。旁边备着的、被别的页面盖住的都不动
    var isFront = true
    var scene = ScenePhase.active
    /// 清屏：双指放大能停住，回桌面变成小窗
    var isClean = false
    var canZoom = true
    var safe: UIEdgeInsets
    /// 右边属于系统栏的宽度，safe.right 里可能还含旁边的面板
    var systemRight: CGFloat
    var obstruction: CGFloat
    /// 左边评论面板的右沿，画面往右让开它
    var dock: CGFloat = 0
    var closesOnTap = false
    var isScrollEnabled: Bool
    var onDoubleTap: (Post, CGPoint) -> Void
    /// 位置从画面左上角算起
    var onTap: (Post, CGPoint) -> Bool
    var onSpread: () -> Void = {}
    var onZoom: (Bool) -> Void = { _ in }
    var onExitClean: () -> Void = {}
    /// 顶部频道栏占的高度，弹幕往下让开
    var topGap: CGFloat = 0

    func makeUIViewController(context: Context) -> FeedPagerController { FeedPagerController(model: model, isFront: isFront, scene: scene) }

    func updateUIViewController(_ vc: FeedPagerController, context: Context) {
        vc.onDoubleTap = onDoubleTap
        vc.onTap = onTap
        vc.onSpread = onSpread
        vc.onZoom = onZoom
        vc.onExitClean = onExitClean
        vc.topGap = topGap
        vc.canZoom = canZoom
        vc.isClean = isClean
        vc.follow(isFront: isFront, scene: scene)
        vc.scrolls = isScrollEnabled
        vc.setSafe(safe, systemRight: systemRight, obstruction: obstruction, dock: dock, closesOnTap: closesOnTap)
    }

    static func dismantleUIViewController(_ vc: FeedPagerController, coordinator: ()) { vc.model.isShown = false; vc.model.pool.stop() }
}

final class FeedPagerController: UIViewController, UICollectionViewDelegate {
    let model: FeedModel
    private(set) var collection: UICollectionView!
    private let layout = UICollectionViewFlowLayout()
    private var source: UICollectionViewDiffableDataSource<Int, String>!
    private var byID: [String: Post] = [:]
    private let cells = NSMapTable<NSString, FeedCell>.strongToWeakObjects()
    private var safe = UIEdgeInsets.zero
    private var systemRight: CGFloat = 0
    private var obstruction: CGFloat = 0
    private var dock: CGFloat = 0
    private var laidOut = CGSize.zero
    private var stepping = false
    /// 半屏面板开着：点画面就是关面板
    private var closesOnTap = false
    var onDoubleTap: ((Post, CGPoint) -> Void)?
    var onTap: ((Post, CGPoint) -> Bool)?

    var onSpread: (() -> Void)?
    var onZoom: ((Bool) -> Void)?
    var onExitClean: (() -> Void)?
    var topGap: CGFloat = 0 { didSet { if topGap != oldValue { eachCell { $0.topGap = topGap } } } }
    var scrolls = true { didSet { if scrolls != oldValue { collection?.isScrollEnabled = scrolls && !isZooming } } }
    /// 正撑着，或者停在放大的样子，这时不翻页
    private var isZooming = false { didSet { collection?.isScrollEnabled = scrolls && !isZooming } }
    var canZoom = true { didSet { if canZoom != oldValue { eachCell { $0.canZoom = canZoom } } } }
    var isClean = false {
        didSet {
            guard isClean != oldValue else { return }
            eachCell { $0.isClean = isClean }
            if !isClean { isZooming = false }
            aimPiP()
        }
    }
    private let pip = PiP()
    private var isFront: Bool
    private var scene: ScenePhase
    /// 回了桌面但小窗没开起来，或者被关掉了
    private var gaveUp = false
    private var waiting: Task<Void, Never>?
    private(set) var isActive: Bool

    init(model: FeedModel, isFront: Bool, scene: ScenePhase) {
        self.model = model
        self.isFront = isFront
        self.scene = scene
        isActive = isFront && scene == .active
        model.pool.setSuspended(!isActive)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func eachCell(_ body: (FeedCell) -> Void) { cells.objectEnumerator()?.forEach { ($0 as? FeedCell).map(body) } }

    // MARK: 播还是停

    func follow(isFront front: Bool, scene now: ScenePhase) {
        guard front != isFront || now != scene else { return }
        let was = scene
        isFront = front
        scene = now
        if now == .active { waiting?.cancel(); gaveUp = false; if pip.isOpen { model.pool.matchPlayer(); pip.comeBack() } }
        if now == .background, was != .background, isClean, front {
            // 系统设置里关了自动小窗就不会开，这时要停下来，不能只剩声音在后台放
            waiting = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled, let self, !self.pip.isOpen else { return }
                self.gaveUp = true
                self.refresh()
            }
        }
        refresh()
    }

    private func refresh() {
        let holds = isClean && !gaveUp && pipLayer != nil
        let on = isFront && (scene == .active || holds)
        guard on != isActive else { return }
        isActive = on
        model.pool.setSuspended(!on)
        // 不在前面的时候可能换过条了（听着的时候），先翻到那条
        if on, collection != nil, !collection.isDragging, !collection.isDecelerating { jump(to: model.index) }
        if on { sync(); settle() }
    }

    /// 现在这条的画面。图文和直播没有小窗
    private var pipLayer: AVPlayerLayer? {
        guard let p = model.current, !p.isGallery, p.live == nil else { return nil }
        return cells.object(forKey: p.id as NSString)?.video.current
    }

    private func aimPiP() { pip.follow(isClean && isFront ? pipLayer : nil) }

    override func viewDidLoad() {
        super.viewDidLoad()
        model.isShown = true
        pip.onClose = { [weak self] in
            guard let self, self.scene != .active else { return }
            self.gaveUp = true
            self.refresh()
        }
        model.onUnzoom = { [weak self] in self?.eachCell { $0.unzoom() } }
        AweClient.logLaunch("pager")
        view.backgroundColor = AmbientView.base
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        collection = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collection.backgroundColor = AmbientView.base
        collection.isPagingEnabled = true
        collection.showsVerticalScrollIndicator = false
        collection.contentInsetAdjustmentBehavior = .never
        collection.scrollsToTop = false
        collection.delegate = self
        view.addSubview(collection)

        let cell = UICollectionView.CellRegistration<FeedCell, String> { [weak self] cell, _, id in
            guard let self, let post = self.byID[id] else { return }
            self.cells.setObject(cell, forKey: id as NSString)
            cell.safe = self.safe
            cell.systemRight = self.systemRight
            cell.configure(post)
            cell.topGap = self.topGap
            cell.onTap = { [weak self] at in
                guard let self, self.onTap?(post, at) != true else { return }
                self.model.pool.togglePause()
            }
            cell.onDoubleTap = { [weak self] in self?.onDoubleTap?(post, $0) }
            cell.isClean = self.isClean
            cell.canZoom = self.canZoom
            cell.onSpread = { [weak self] in self?.isZooming = true; self?.onSpread?() }
            cell.onZoom = { [weak self] on in self?.isZooming = on; self?.onZoom?(on) }
            cell.onExitClean = { [weak self] in self?.isZooming = false; self?.onExitClean?() }
            cell.video.onSwap = { [weak self] in self?.aimPiP() }
            cell.gallery.onTurn = { [weak self, weak cell] page in
                guard let cell else { return }
                self?.model.pool.turned(cell.gallery, to: page)
            }
            self.attach(cell, to: post)
        }
        source = .init(collectionView: collection) { c, path, id in c.dequeueConfiguredReusableCell(using: cell, for: path, item: id) }
        model.onChange = { [weak self] reset in self?.apply(reset: reset) }
        model.pool.onPause = { [weak self] on in
            guard let self, let id = self.model.pool.currentID else { return }
            self.cells.object(forKey: id as NSString)?.setPaused(on)
        }
        model.onStep = { [weak self] by in self?.step(by) }
        // 开了自动播放：一条放完翻下一条；没开就循环当前这条
        model.pool.onReachEnd = { [weak self] in self?.advanceOnEnd() ?? false }
        apply(reset: true)
    }

    private func apply(reset: Bool) {
        byID = Dictionary(model.posts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var snap = NSDiffableDataSourceSnapshot<Int, String>()
        snap.appendSections([0])
        snap.appendItems(model.posts.map(\.id))
        source.apply(snap, animatingDifferences: !reset && view.window != nil) { [weak self] in
            guard let self else { return }
            if reset { self.jump(to: self.model.index) }
            self.sync()
            self.settle()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.size != laidOut, view.bounds.width > 0 else { return }
        // 转屏、折叠、分屏：换尺寸后仍停在原来那一条
        laidOut = view.bounds.size
        let keep = model.index
        // 转的时候上下两条会滑进来，正看着的压在它们上面
        eachCell { $0.layer.zPosition = $0.post?.id == model.current?.id ? 1 : 0 }
        collection.frame = view.bounds
        layout.itemSize = laidOut
        layout.invalidateLayout()
        collection.layoutIfNeeded()
        jump(to: keep)
        sync()
        settle()
    }

    private func jump(to i: Int) {
        guard laidOut.height > 0 else { return }
        collection.setContentOffset(CGPoint(x: 0, y: CGFloat(i) * laidOut.height), animated: false)
    }

    private func step(_ by: Int) {
        let i = model.index + by
        guard model.posts.indices.contains(i), !collection.isDragging, !collection.isDecelerating else { return }
        stepping = true
        collection.setContentOffset(CGPoint(x: 0, y: CGFloat(i) * laidOut.height), animated: true)
    }

    /// 当前这条放完了。开了自动播放、正看着、不在清屏/小窗里，就翻下一条；否则返回 false 让它循环
    private func advanceOnEnd() -> Bool {
        // 小窗里默认续播：划不了，只能自动往下
        if pip.isOpen { return advanceInPiP() }
        guard AutoPlay.on, isActive, isFront, scene == .active, !isClean else { return false }
        let next = model.index + 1
        guard model.posts.indices.contains(next) else { if model.hasMore { Task { await model.loadMore() } }; return false }
        step(1)
        return true
    }

    /// 小窗里当前这条放完：找下一条能播的视频（跳过图集、直播），在同一个播放器里换上
    private func advanceInPiP() -> Bool {
        var i = model.index + 1
        while model.posts.indices.contains(i), model.posts[i].isGallery || model.posts[i].live != nil { i += 1 }
        guard model.posts.indices.contains(i) else { if model.hasMore { Task { await model.loadMore() } }; return false }
        model.advancePiP(to: i)
        return true
    }

    func setSafe(_ s: UIEdgeInsets, systemRight r: CGFloat, obstruction o: CGFloat, dock d: CGFloat, closesOnTap closes: Bool) {
        systemRight = r
        if closes != closesOnTap {
            closesOnTap = closes
            for case let cell as FeedCell in collection?.visibleCells ?? [] { cell.closesOnTap = closes }
        }
        guard safe != s || obstruction != o || dock != d else { return }
        // 面板进出时画面跟着让位；手指拖着面板时每次只差几个点，直接到位；转屏不加动画
        let slides = (safe.right != s.right || dock != d || abs(obstruction - o) > 40) && view.window != nil && view.bounds.size == laidOut
        safe = s
        obstruction = o
        dock = d
        guard collection != nil else { return }
        let change = {
            for case let cell as FeedCell in self.collection.visibleCells {
                cell.safe = s
                cell.systemRight = r
                cell.obstruction = o
                cell.dock = d
                if slides { cell.layoutIfNeeded() }
            }
        }
        slides ? UIView.animate(springDuration: 0.42, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: change) : change()
    }

    // MARK: 滚动

    func scrollViewDidScroll(_ s: UIScrollView) { if s.isTracking || s.isDecelerating || s.isDragging || stepping { sync() } }
    func scrollViewDidEndScrollingAnimation(_ s: UIScrollView) { stepping = false; sync(); settle() }
    func scrollViewDidEndDecelerating(_ s: UIScrollView) { sync(); settle() }
    func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate: Bool) { if !willDecelerate { sync(); settle() } }

    func collectionView(_ c: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt path: IndexPath) {
        guard let cell = cell as? FeedCell, let post = cell.post else { return }
        cell.safe = safe
        cell.systemRight = systemRight
        cell.obstruction = obstruction
        cell.dock = dock
        cell.closesOnTap = closesOnTap
        cell.setPaused(false, animated: false)
        attach(cell, to: post)
    }

    /// 过了半页就换当前条：声音和画面跟着手指走，不等停稳
    private func sync() {
        guard isActive, laidOut.height > 0, !model.posts.isEmpty else { return }
        let i = min(max(Int((collection.contentOffset.y / laidOut.height).rounded()), 0), model.posts.count - 1)
        let post = model.posts[i]
        guard i != model.index || model.pool.currentID != post.id else { return }
        model.moved(to: i)
        attach(post.id)
        aimPiP()
    }

    private func settle() {
        guard isActive else { return }
        model.settled()
        for i in [model.index - 1, model.index, model.index + 1] where model.posts.indices.contains(i) { attach(model.posts[i].id) }
    }

    private func attach(_ id: String) {
        guard let cell = cells.object(forKey: id as NSString), let post = cell.post, post.id == id else { return }
        attach(cell, to: post)
    }

    private func attach(_ cell: FeedCell, to post: Post) {
        // 正在听，画面在那边
        guard isActive || !model.pool.listens else { return }
        if post.isGallery { model.pool.attach(cell.gallery, to: post.id); return }
        model.pool.attach(cell.video, to: post.id)
        model.pool.attach(cell.danmaku, to: post.id)
    }
}

/// 自动连播：设置里的开关，看视频时一条放完翻下一条
enum AutoPlay {
    static var on: Bool {
        get { UserDefaults.standard.bool(forKey: "play.autonext") }
        set { UserDefaults.standard.set(newValue, forKey: "play.autonext") }
    }
}
