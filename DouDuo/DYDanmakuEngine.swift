import SwiftUI
import QuartzCore

// MARK: - 抖音式实时弹幕引擎
//
// 老板要的抖音行为：
//   1. 长弹幕跑得快、短弹幕跑得慢（每条用固定的「过屏时长」，而不是固定速度）；
//   2. 字体大一点；
//   3. 快进/拖动：清空屏上弹幕，从新位置重新出；
//   4. 开头不卡。
//
// 原来的做法：把整条视频的弹幕一次性排好（预先算每条的轨道和出场时刻），渲染层按时钟去「查表」。
// 长视频的弹幕是分段到达的（30 秒一段），每到一段就整片重排一次、并把屏上所有图层清掉重放，
// 于是开头几秒（各段陆续到达时）弹幕一跳一跳、一卡一卡。
//
// 现在改成实时调度（跟抖音一样）：
//   - 只维护「此刻在屏上的弹幕」。每帧看下一条该出场的弹幕，找一条右侧已腾出空位的轨道放进去；
//   - 新数据到了只是并入「待出场队列」，不影响已经在飞的弹幕；
//   - 每条一旦出场，它自己的起点和速度就固定，位置 = 起点 - (now - 出场时刻) × 自己的速度，绝不回头修；
//   - 跳转/暂停后重新开始就清屏，从当前时间往后排。

enum DYDanmakuStyle {
    /// 抖音的弹幕比原来大一号（原来 15）
    static let fontSize: CGFloat = 17
    static let laneHeight: CGFloat = 32
    /// 一条弹幕从右边进屏到左边完全出屏用的时间：短的偏慢、长的偏快（抖音观感）
    /// 过屏时长按长度线性插值：屏宽的弹幕约 8.5s，宽度为屏宽 60% 以上的长弹幕约 6.0s
    static func travelSeconds(width: CGFloat, screen: CGFloat) -> Double {
        let ratio = Double(max(0, min(1, width / max(screen * 0.6, 1))))
        return 8.5 - 2.5 * ratio
    }
    /// 同一条轨道上后一条与前一条的最小间距（pt）
    static let gap: CGFloat = 24
    /// 待出场的弹幕最多能晚多少秒出来（轨道一直满就丢掉，跟抖音一样）
    static let maxDelay: Double = 2.5
}

/// 一条正在屏上飞的弹幕
private struct DYFlying {
    let id: String
    let layer: CALayer
    let width: CGFloat
    let lane: Int
    var born: Double        // 出场时的视频时间（截屏定格恢复时会平移，重新对齐视觉位置）
    let speed: CGFloat      // pt / 视频秒
    let screen: CGFloat
    func x(at t: Double) -> CGFloat { screen - CGFloat(t - born) * speed }
    /// 尾巴完全进屏、并且留够间距的时刻：之后同轨道才能放下一条（并且考虑后一条更快会追上）
    func tailX(at t: Double) -> CGFloat { x(at: t) + width }
}

/// 弹幕位图渲染：文字测量 + 带阴影绘制，纯函数无共享状态，可在后台线程调用。
/// 老板 12-03：从出场帧同步渲染挪到后台预渲染，修弹幕一卡一卡。
private func ddRenderDanmakuBitmap(text: String) -> (CGImage, CGSize)? {
    let font = UIFont.systemFont(ofSize: DYDanmakuStyle.fontSize, weight: .semibold)
    // 老板 12-04：描边版（strokeWidth -4）字面被黑边吃薄，看上去发虚，回退到原来的投影。
    // 注意：投影的高斯模糊只发生在「后台预渲染」这一次，不进主线程；出场帧只读缓存，
    // 所以这里用 NSShadow 不会把卡顿带回来（卡顿来自出场帧同步渲染，见 image(for:)）。
    let shadow = NSShadow()
    shadow.shadowColor = UIColor.black.withAlphaComponent(0.7)
    shadow.shadowBlurRadius = 1.5
    shadow.shadowOffset = CGSize(width: 0, height: 1)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: UIColor.white.withAlphaComponent(0.95),
        .shadow: shadow,
    ]
    let ns = text as NSString
    let size = ns.size(withAttributes: attrs)
    let pad: CGFloat = 3
    let box = CGSize(width: ceil(size.width) + pad * 2, height: ceil(size.height) + pad * 2)
    let fmt = UIGraphicsImageRendererFormat.preferred()
    fmt.opaque = false
    let img = UIGraphicsImageRenderer(size: box, format: fmt).image { _ in
        ns.draw(at: CGPoint(x: pad, y: pad), withAttributes: attrs)
    }
    guard let cg = img.cgImage else { return nil }
    return (cg, box)
}

final class DYDanmakuEngineView: UIView {
    private let clip = CALayer()
    private var queue: [DYDanmaku] = []        // 已拉到的全部弹幕（按 offset 排序）；跳回前面时从这里重排
    private var queued = Set<String>()        // 已收进 queue 的 id，防重复
    private var cursor = 0                    // queue 中下一条要看的位置
    private var done = Set<String>()          // 本轮（上次清屏后）已出场或已丢弃的 id
    private var flying: [DYFlying] = []
    private var pool: [CALayer] = []
    private var images: [String: CGImage] = [:]
    private var sizes: [String: CGSize] = [:]
    private var imageOrder: [String] = []           // 图片缓存淘汰顺序（先进先出）
    private var lastShown: [String: Double] = [:]   // 去重：同文本 10s 内不重复
    /// 上次处理过的弹幕内容指纹。播放器 0.25s 一次的 timeObserver 会把同一份 items 反复传进来，
    /// 之前每次都全量 filter（弹幕多时到数千条，4Hz × O(n) 持续吃主线程）。指纹不变就直接跳过。
    private var lastMergeFingerprint = ""
    private var link: CADisplayLink?
    /// 60fps 足够滚动文字顺滑；长时间挂在 120fps 会积热降频，反而越看越卡。
    /// 运行中每 2 秒复查一次热状态，升温就降到 30fps，避免「停留久了开始卡顿」。
    private var lastThermal: ProcessInfo.ThermalState = .nominal
    private var thermalCheckAt: CFTimeInterval = 0
    /// 老板 12-04：位移改由 Core Animation 插值后，逐帧回调不再决定画面平滑度，
    /// 只负责「到点出场」和「到期回收」。30fps 的出场误差是 33ms（滚动文字上看不出来），
    /// 但主线程唤醒次数直接砍半——这是持续刷视频时机身温度的一小半。
    private func frameRange(for state: ProcessInfo.ThermalState) -> CAFrameRateRange {
        switch state {
        case .serious, .critical:
            return CAFrameRateRange(minimum: 20, maximum: 24, preferred: 24)
        default:
            return CAFrameRateRange(minimum: 28, maximum: 30, preferred: 30)
        }
    }
    private var clock = DYDanmakuClock()
    private var lanes = 0
    private var lastT: Double = -1
    private var deduplicate = true
    private var maxPerSecond = 4
    private var spawnedAt: [Double] = []      // 最近一秒的出场时刻（限流）
    // 诊断
    private var lastTS: CFTimeInterval = 0
    private var gaps: [Double] = []
    private var maxOn = 0
    private var spawned = 0
    private var dropped = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clip.masksToBounds = true
        layer.addSublayer(clip)
        // 切后台时立刻停 DisplayLink，不等 0.25s timeObserver 间接把 clock.playing 改成 false。
        // 原来后台还可能再跑几帧，正好撞上 iOS 27 生成应用快照。
        NotificationCenter.default.addObserver(self, selector: #selector(appWillResign),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        // 老板 12-04：系统截屏那一下卡。截屏会冻结整个 view hierarchy 做快照，
        // 此刻几十条弹幕的 CA 位移动画 + 30fps DisplayLink 都在跟快照抢渲染服务。
        // 截屏瞬间先把动画定格、停掉逐帧刷新，快照完成后再恢复。
        NotificationCenter.default.addObserver(self, selector: #selector(didTakeScreenshot),
                                               name: UIApplication.userDidTakeScreenshotNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(releaseImageCache),
                                               name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit {
        NotificationCenter.default.removeObserver(self)
        screenshotResumeWork?.cancel()
        stop()
    }

    @objc private func appWillResign() { stop() }
    @objc private func appDidBecomeActive() { if clock.playing && hasWork { start() } }

    /// 系统截屏会冻结整个 view hierarchy 做快照，此刻屏幕上每条弹幕的 CA 位移动画
    /// 都会参与快照合成，几十条一起抢渲染服务 → 截屏那一下明显顿。
    /// 通知在快照完成后才到，定格能减少的是「截屏后缩略图停留」这一小段 App 继续满速
    /// 跑弹幕带来的卡顿与发热；快照瞬间本身由系统控制，App 侧无法介入。
    /// 收到通知后：把所有在飞弹幕的动画定格在原地、停掉 DisplayLink；
    /// 0.4 秒后（缩略图动画已结束）按当前位置重新挂动画、恢复逐帧。
    private var screenshotResumeWork: DispatchWorkItem?
    @objc private func didTakeScreenshot() {
        guard !flying.isEmpty else { return }
        screenshotResumeWork?.cancel()
        let t = clock.now(Date())
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for f in flying { freeze(f, at: t) }
        CATransaction.commit()
        stop()   // 快照期间不提交任何逐帧事务
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.window != nil else { return }
            let now = self.clock.now(Date())
            let rate = max(self.clock.rate * (1 + self.clock.slew), 0.05)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for f in self.flying { self.bindMove(f, at: now, rate: rate) }
            CATransaction.commit()
            if self.clock.playing && self.hasWork { self.start() }
        }
        screenshotResumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    /// 内存紧张时只丢位图缓存；在屏 layer 已持有 CGImage，不影响当前显示。
    @objc private func releaseImageCache() {
        images.removeAll(keepingCapacity: false)
        sizes.removeAll(keepingCapacity: false)
        imageOrder.removeAll(keepingCapacity: false)
    }

    func update(items: [DYDanmaku], clock c: DYDanmakuClock, regionTop: CGFloat, regionHeight: CGFloat,
                lanes l: Int, density: DYDanmakuPolicy.Density, deduplicate dd: Bool) {
        let jumped = c.epoch != clock.epoch
        clock = c
        lanes = l
        deduplicate = dd
        maxPerSecond = density.maxPerSecond * 3   // 抖音密度：每秒能出的条数比原来宽
        CATransaction.begin(); CATransaction.setDisableActions(true)
        clip.frame = CGRect(x: 0, y: regionTop, width: bounds.width, height: regionHeight)
        CATransaction.commit()
        merge(items)
        if jumped { restart(at: clock.now(Date())) }
        if clock.playing && hasWork { start() } else { stop() }
        render(clock.now(Date()))
    }

    /// 没有在飞的、也没有待出场的弹幕时不跑逐帧刷新（否则 120 帧空转。真机：弹幕刷新占主线程约 1 成）
    private var hasWork: Bool { !flying.isEmpty || cursor < queue.count }

    /// 队列硬上限：超长视频/直播分段弹幕持续到达时，queue/queued 之前只增不减，播放越久内存越大
    private static let queueCap = 2000

    /// 新到的弹幕并入队列；已经在飞的不受影响，过去时间点的不倒着补（跟抖音一样）
    private func merge(_ items: [DYDanmaku]) {
        // 同一份 items 0.25s 一次重复传入时不再全量扫描。指纹 = 数量 + 首尾 id，
        // 新增弹幕（含中间插入）和换视频都会改变它，保证不漏。
        let fp = "\(items.count)|\(items.first?.id ?? "")|\(items.last?.id ?? "")"
        if fp == lastMergeFingerprint { return }
        lastMergeFingerprint = fp
        let fresh = items.filter { $0.offset.isFinite && $0.offset >= 0 && !$0.id.isEmpty && !queued.contains($0.id) }
        guard !fresh.isEmpty else { return }
        for d in fresh { queued.insert(d.id) }
        let resumeFrom = cursor < queue.count ? queue[cursor].offset : (lastT >= 0 ? lastT : 0)
        queue = (queue + fresh).sorted { $0.offset == $1.offset ? $0.id < $1.id : $0.offset < $1.offset }
        cursor = queue.firstIndex { $0.offset >= resumeFrom } ?? queue.count
        // 裁剪已播过的旧弹幕（cursor 之前且不在飞），同步清 queued/done 里的 id，防无界增长
        if queue.count > Self.queueCap {
            let dropCount = queue.count - Self.queueCap
            let doomed = Array(queue.prefix(dropCount))
            queue.removeFirst(dropCount)
            for d in doomed where !flying.contains(where: { $0.id == d.id }) {
                queued.remove(d.id); done.remove(d.id)
                // lastShown 的 key 是归一化文本（见 spawn），不是 id；用 id 删永远删不掉，会一直涨
                lastShown.removeValue(forKey: DYDanmakuPolicy.normalized(d.text))
            }
            cursor = max(0, cursor - dropCount)
        }
        // 老板 12-03：新弹幕到位就后台预渲染位图，出场帧不再同步绘制（修一卡一卡）
        prewarmBitmaps()
    }

    /// 跳转/重新开始：清屏，从 t 往后排
    private func restart(at t: Double) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for f in flying {
            f.layer.removeAllAnimations()   // 动画挂在这一层上，不清掉回池后会带着旧轨迹
            f.layer.removeFromSuperlayer(); pool.append(f.layer)
        }
        CATransaction.commit()
        flying.removeAll()
        spawnedAt.removeAll()
        lastShown.removeAll()
        done.removeAll()
        lastMergeFingerprint = ""   // 允许跳转后重新接收同一批 items
        // 从新位置往后排（抖音：快进/拖动后清屏，从当前时间重新出）
        cursor = queue.firstIndex { $0.offset >= t } ?? queue.count
        lastT = t
    }

    /// 是否还在窗口里。只用标记、不在 stop() 里直接读 `window`：
    /// stop() 会被 `deinit` 和 `dismantleUIView` 调用，那时碰 UIKit 视图状态并不稳妥。
    private var inWindow = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        inWindow = window != nil
        if !inWindow { stop() } else if clock.playing && hasWork { start() }
    }

    private func start() {
        guard link == nil, window != nil, !DDPerfExperiment.off("DANMAKU") else { return }
        let l = CADisplayLink(target: DYDanmakuEngineTick(self), selector: #selector(DYDanmakuEngineTick.tick(_:)))
        lastThermal = ProcessInfo.processInfo.thermalState
        l.preferredFrameRateRange = frameRange(for: lastThermal)
        thermalCheckAt = 0
        l.add(to: .main, forMode: .common)
        link = l
        lastTS = 0
    }

    func stop() {
        #if DEBUG
        if link != nil { DDDanmakuIdleStat.stops += 1 }
        #endif
        // 切后台 / 被评论或设置盖住 / 截屏：系统会对整个 view hierarchy 做快照。
        // 只 invalidate DisplayLink 不够 —— 已挂在 layer 上的 position.x 动画仍在渲染服务
        // 上满速跑，跟快照抢资源，表现为「返回桌面卡」。这里先把在飞弹幕定格在当前视觉
        // 位置，并把 motionPlaying 置 false，下次 render 检测到播放状态变化会按新时间重挂。
        // 只在「还在窗口里」时定格：离开窗口（页面被销毁、dismantleUIView、deinit）时层马上
        // 就要一起释放，再去提交一次 CATransaction 纯属浪费。
        if inWindow, !flying.isEmpty {
            let t = clock.now(Date())
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for f in flying { freeze(f, at: t) }
            CATransaction.commit()
            motionPlaying = false
        }
        link?.invalidate(); link = nil
    }

    #if DEBUG
    static var idleStops: Int { DDDanmakuIdleStat.stops }
    #else
    static var idleStops: Int { -1 }
    #endif
    private var wakeToken = 0
    private func scheduleWake(after seconds: Double) {
        wakeToken &+= 1
        let token = wakeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, seconds)) { [weak self] in
            guard let self, token == self.wakeToken, self.clock.playing, self.window != nil else { return }
            self.start()
        }
    }

    fileprivate func tick(_ l: CADisplayLink) {
        #if DEBUG
        if lastTS > 0 {
            gaps.append(l.timestamp - lastTS)
            if gaps.count >= 480 {
                let avg = gaps.reduce(0, +) / Double(gaps.count)
                let over = gaps.filter { $0 > 0.02 }.count
                let p95 = gaps.sorted()[Int(Double(gaps.count) * 0.95)]
                DYLiveModel.log("DDDMFRAME idleStops=\(Self.idleStops) fps=\(Int(1 / max(avg, 0.001))) p95=\(Int(p95 * 1000))ms over20ms=\(over)/\(gaps.count) maxOnScreen=\(maxOn) spawned=\(spawned) dropped=\(dropped) queue=\(queue.count - cursor) engine=live")
                gaps.removeAll(); maxOn = 0; spawned = 0; dropped = 0
            }
        }
        lastTS = l.timestamp
        #endif
        if l.timestamp - thermalCheckAt > 2 {
            thermalCheckAt = l.timestamp
            let state = ProcessInfo.processInfo.thermalState
            if state.rawValue != lastThermal.rawValue {
                lastThermal = state
                link?.preferredFrameRateRange = frameRange(for: state)
            }
        }
        let lead = l.targetTimestamp - CACurrentMediaTime()
        render(clock.now(Date().addingTimeInterval(max(0, lead))))
    }

    private func render(_ t: Double) {
        let w = bounds.width
        guard w > 0 else { return }
        // 时间倒退（不是用户跳转，比如循环回开头）：清屏重排
        if lastT >= 0, t + 0.5 < lastT { restart(at: t) }
        lastT = t
        CATransaction.begin(); CATransaction.setDisableActions(true)
        spawn(upTo: t, screen: w)
        var keep: [DYFlying] = []
        keep.reserveCapacity(flying.count)
        for f in flying {
            // 老板 12-04：位移交给 Core Animation 插值，这里不再逐帧写 position。
            // 只做到期回收——原来每帧对在屏的每条弹幕赋一次 position，20 条就是每秒 1200 次
            // 渲染树提交，是弹幕「一多就掉帧」的主要成本。
            if f.x(at: t) + f.width < 0 {
                f.layer.removeAllAnimations()
                f.layer.removeFromSuperlayer(); pool.append(f.layer)
                continue
            }
            keep.append(f)
        }
        flying = keep
        syncMotion(at: t)
        CATransaction.commit()
        maxOn = max(maxOn, flying.count)
        // 屏上没有在飞的：队列排完就停；下一条还早（>0.4s）就停掉、到点前再起（不在等待期间 120 帧空转）
        if flying.isEmpty {
            if cursor >= queue.count { stop() }
            else {
                let wait = (queue[cursor].offset - t) / max(clock.rate, 0.1)
                if wait > 0.4 { stop(); scheduleWake(after: wait - 0.15) }
            }
        }
    }

    // MARK: 位移动画（Core Animation 插值）

    /// 弹幕位移完全交给渲染服务：出场时挂一条线性 `position.x` 动画，之后主线程一次都不再算位置。
    /// 只有「播放/暂停」和「倍速档位变化」需要重挂或定格，频率极低。
    private static let moveKey = "dy.danmaku.move"
    /// 上次挂动画用的倍速档位。刻意用不含 slew 的 `clock.rate`：slew 每秒都在 ±8% 微调，
    /// 跟着它重挂动画会反过来把弹幕抖成「一卡一卡」。
    private var animRate: Double = 1
    /// 上一次同步时的播放状态；只有「播放↔暂停」和「倍速档位」变化才需要全量重挂
    private var motionPlaying: Bool?

    private func syncMotion(at t: Double) {
        let playing = clock.playing
        let baseRate = clock.rate
        let stateChanged = motionPlaying != playing
        let rateChanged = abs(baseRate - animRate) > 0.01
        motionPlaying = playing
        if rateChanged { animRate = baseRate }
        // 常态（一直在播、倍速没变）：什么都不用做——新出场的弹幕在 spawn 里已经挂好动画。
        guard stateChanged || rateChanged else { return }
        let rate = max(baseRate * (1 + clock.slew), 0.05)
        for f in flying {
            let running = f.layer.animation(forKey: Self.moveKey) != nil
            if playing {
                if !running || rateChanged { bindMove(f, at: t, rate: rate) }
            } else if running {
                freeze(f, at: t)
            }
        }
    }

    /// 从「此刻应在的位置」挂一条到左边缘外的线性动画。
    /// 起点一律用数学位置 `f.x(at:)`，不能用 `presentation()`：
    /// 从池里复用的 layer 上一轮已经把 model 停在 -width，读 presentation 会拿到屏幕外的旧值，
    /// 算出来 remain ≈ 0，新弹幕就一动不动地挂在屏外了。
    private func bindMove(_ f: DYFlying, at t: Double, rate: Double) {
        let current = f.x(at: t)
        let remain = current + f.width
        guard remain > 0.5 else { return }
        let pxPerSec = max(CGFloat(f.speed) * CGFloat(rate), 1)
        let dur = CFTimeInterval(remain / pxPerSec)
        f.layer.removeAnimation(forKey: Self.moveKey)
        let a = CABasicAnimation(keyPath: "position.x")
        a.fromValue = current
        a.toValue = -f.width
        a.duration = max(dur, 0.02)
        a.timingFunction = CAMediaTimingFunction(name: .linear)
        a.isRemovedOnCompletion = true
        f.layer.add(a, forKey: Self.moveKey)
        f.layer.position = CGPoint(x: -f.width, y: f.layer.position.y)   // model 值 = 终点
    }

    /// 暂停：把动画定格在当前位置，改由 model 值持有
    private func freeze(_ f: DYFlying, at t: Double) {
        let current = f.layer.presentation()?.position.x ?? f.x(at: t)
        f.layer.removeAnimation(forKey: Self.moveKey)
        f.layer.position = CGPoint(x: current, y: f.layer.position.y)
    }

    /// 让到点的弹幕出场：找右侧空出来、而且不会被追尾的轨道
    private func spawn(upTo t: Double, screen: CGFloat) {
        guard lanes > 0 else { cursor = queue.count; return }
        spawnedAt.removeAll { t - $0 > 1 }
        while cursor < queue.count, queue[cursor].offset <= t {
            let d = queue[cursor]
            cursor += 1
            if done.contains(d.id) { continue }
            if t - d.offset > DYDanmakuStyle.maxDelay { done.insert(d.id); dropped += 1; continue }   // 太迟了，丢掉
            let key = DYDanmakuPolicy.normalized(d.text)
            if key.isEmpty { continue }
            if deduplicate, let last = lastShown[key], d.offset - last < 10 { done.insert(d.id); continue }
            // 位图必须已在后台渲染好才出场：主线程不画字，缺图就原地等一帧（弹幕按时间有序，不跳过）
            guard let size = sizes[d.id], let cg = images[d.id] else {
                _ = image(for: d)   // 未渲染的在这里派发后台
                cursor -= 1
                break
            }
            if spawnedAt.count >= maxPerSecond { cursor -= 1; break }   // 这一秒满了，下一帧再看
            let travel = DYDanmakuStyle.travelSeconds(width: size.width, screen: screen)
            let speed = (screen + size.width) / CGFloat(travel)
            guard let lane = freeLane(at: t, width: size.width, speed: speed, screen: screen) else {
                // 轨道都满：先放回队列，下一帧再试（最多等 maxDelay）
                cursor -= 1
                break
            }
            let layer = pool.popLast() ?? CALayer()
            layer.removeAllAnimations()     // 复用的 layer 可能还挂着上一轮的位移动画
            layer.anchorPoint = .zero
            layer.contentsScale = UIScreen.main.scale
            layer.contents = cg
            layer.bounds = CGRect(origin: .zero, size: size)
            layer.position = CGPoint(x: screen, y: CGFloat(lane) * DYDanmakuStyle.laneHeight)
            clip.addSublayer(layer)
            let f = DYFlying(id: d.id, layer: layer, width: size.width, lane: lane,
                             born: t, speed: speed, screen: screen)
            flying.append(f)
            // 出场即挂位移动画：之后这条弹幕的滚动完全由渲染服务负责，主线程不再介入
            bindMove(f, at: t, rate: max(clock.rate * (1 + clock.slew), 0.05))
            lastShown[key] = d.offset
            done.insert(d.id)
            spawnedAt.append(t)
            spawned += 1
        }
    }

    /// 复用缓冲：freeLane 每次弹幕出场都调用，原来每次新建一个 lanes 长度的可选数组。
    /// 保留一块缓冲反复清零，消除高频小分配。
    private var laneBuffer: [DYFlying?] = []

    /// 一条轨道能放：上一条的尾巴已经离开右边缘至少 gap，且新的（可能更快）在上一条离屏之前追不上它
    private func freeLane(at t: Double, width: CGFloat, speed: CGFloat, screen: CGFloat) -> Int? {
        if laneBuffer.count != lanes {
            laneBuffer = [DYFlying?](repeating: nil, count: lanes)
        } else {
            for i in laneBuffer.indices { laneBuffer[i] = nil }
        }
        for f in flying where f.lane < lanes {
            if let cur = laneBuffer[f.lane], cur.born >= f.born { continue }
            laneBuffer[f.lane] = f
        }
        for lane in 0..<lanes {
            guard let prev = laneBuffer[lane] else { return lane }
            let tail = prev.tailX(at: t)
            guard tail + DYDanmakuStyle.gap <= screen else { continue }
            if speed > prev.speed {
                // 新的更快：算它追上前一条尾巴的时刻，必须晚于前一条完全离开左边
                let prevExit = Double((prev.x(at: t) + prev.width) / prev.speed)          // 前一条还要多久离屏
                let catchUp = Double((screen - tail - DYDanmakuStyle.gap) / (speed - prev.speed))
                if catchUp < prevExit { continue }
            }
            return lane
        }
        return nil
    }

    private func image(for d: DYDanmaku) -> CGImage? {
        if let i = images[d.id] { return i }
        // 老板 12-04：出场帧绝不在这里渲染。主线程建 bitmap context + 中文文本测量 + 投影模糊，
        // 单条就要几毫秒，弹幕一密就是「一下一下卡」——和 12-03 之前的老毛病同源。
        // 未就绪就派发后台，本帧不出场（spawn 会原地等一帧），等渲染完自然补上。
        if !rendering.contains(d.id) { dispatchRender([(d.id, d.text)]) }
        return nil
    }

    /// 主线程写入缓存（含淘汰）。后台渲染完回主线程调这个，字典只在主线程读写，无数据竞争。
    private func store(_ cg: CGImage, _ box: CGSize, for id: String) {
        // 满 150 只淘汰最早的一半，平滑回收；在屏 layer 已持有 CGImage，淘汰不影响显示。
        // 12-07：上限从 800 降到 300。12-09 再降到 150：单条 @3x 位图可达 200~450KB，
        // 300 张估 60~70MB，是截图/切后台时的隐藏大头；同一条视频同屏弹幕只有几十条，
        // 缓存 150 足够命中，再多是纯占内存。
        if images.count > 150 {
            let drop = min(75, imageOrder.count)
            for k in imageOrder.prefix(drop) { images.removeValue(forKey: k); sizes.removeValue(forKey: k) }
            imageOrder.removeFirst(drop)
        }
        images[id] = cg
        sizes[id] = box
        imageOrder.append(id)
    }

    /// 弹幕并入队列后，提前把即将出场的一批位图在后台渲染好。
    /// 老板 12-03：出场帧同步渲染「文字测量+阴影位图」阻塞主线程，弹幕一卡一卡。
    /// 后台渲染完回主线程写缓存，出场帧只读命中，不再阻塞。
    private let imageQueue = DispatchQueue(label: "dd.danmaku.bitmap", qos: .utility)
    private var rendering = Set<String>()   // 正在后台渲染的 id，防重复派发
    private func prewarmBitmaps() {
        // 机器已经热了就别再往后台塞位图渲染：后台抢 CPU + 回主线程写缓存会反过来卡住播放帧。
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { return }
        // 只预热 cursor 之后紧邻的一批（弹幕按时间排序，这些最先出场）。
        // 原来一次 48 条：一批 30 秒的弹幕到位时会连续排好几组 48 条渲染，
        // 回主线程一次性写几百个位图，正好卡在滑动/起播那一帧；降到 16 条更平滑。
        let end = min(queue.count, cursor + 16)
        let pending = (cursor..<end).compactMap { i -> DYDanmaku? in
            let d = queue[i]
            return images[d.id] == nil && !rendering.contains(d.id) ? d : nil
        }
        guard !pending.isEmpty else { return }
        for d in pending { rendering.insert(d.id) }
        // 只传文本（String 值类型），不捕获 self / DYDanmaku 对象
        dispatchRender(pending.map { ($0.id, $0.text) })
    }

    /// 派发一批位图到后台渲染。prewarm 与出场兜底共用。
    /// 失败时也要把 id 从 rendering 摘掉并标记 done，否则 cursor 会永远卡在这一条上（原地死等）。
    private func dispatchRender(_ texts: [(String, String)]) {
        guard !texts.isEmpty else { return }
        for (id, _) in texts { rendering.insert(id) }
        imageQueue.async { [weak self] in
            var results: [(String, CGImage, CGSize)] = []
            results.reserveCapacity(texts.count)
            var failed: [String] = []
            for (id, text) in texts {
                if let (cg, box) = ddRenderDanmakuBitmap(text: text) { results.append((id, cg, box)) }
                else { failed.append(id) }
            }
            // 转成 let 再交给主线程：避免闭包捕获 var（并发检查会报变异捕获）
            let ready = results
            let broken = failed
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for (id, cg, box) in ready {
                    self.rendering.remove(id)
                    if self.images[id] == nil { self.store(cg, box, for: id) }
                }
                for id in broken {
                    self.rendering.remove(id)
                    self.done.insert(id)
                }
            }
        }
    }
}

/// CADisplayLink 强引用 target：弱引用中转，视图销毁不泄漏
private final class DYDanmakuEngineTick: NSObject {
    weak var view: DYDanmakuEngineView?
    init(_ v: DYDanmakuEngineView) { view = v }
    @objc func tick(_ l: CADisplayLink) {
        guard let view else { l.invalidate(); return }
        MainActor.assumeIsolated { view.tick(l) }
    }
}

struct DYDanmakuLiveSurface: UIViewRepresentable {
    let items: [DYDanmaku]
    let clock: DYDanmakuClock
    let regionTop: CGFloat
    let regionHeight: CGFloat
    let lanes: Int
    let density: DYDanmakuPolicy.Density
    let deduplicate: Bool

    func makeUIView(context: Context) -> DYDanmakuEngineView { DYDanmakuEngineView() }
    func updateUIView(_ v: DYDanmakuEngineView, context: Context) {
        v.update(items: items, clock: clock, regionTop: regionTop, regionHeight: regionHeight,
                 lanes: lanes, density: density, deduplicate: deduplicate)
    }
    static func dismantleUIView(_ v: DYDanmakuEngineView, coordinator: ()) { v.stop() }
}

#if DEBUG
enum DDDanmakuIdleStat { static var stops = 0 }
#endif
