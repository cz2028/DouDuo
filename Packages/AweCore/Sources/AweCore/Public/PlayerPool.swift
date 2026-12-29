// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Observation
import UIKit

/// 当前这条的播放状态。只有进度条读它，别的界面不跟着刷新。
@MainActor
@Observable
public final class PlaybackClock {
    public internal(set) var time: Double = 0
    public internal(set) var duration: Double = 0
    public internal(set) var isPaused = false
    public internal(set) var isWaiting = false
    public internal(set) var quality: Quality = .auto
    /// 正在后台准备的清晰度，备好才换上
    public internal(set) var pendingQuality: Quality?
    /// 图集：一共几张、现在第几张、这一张走到哪了。不是图集时 pageCount 是 0
    public internal(set) var pageCount = 0
    public internal(set) var page = 0
    public internal(set) var pageProgress: Double = 0
    /// 手动翻过，不再自己往后走
    public internal(set) var isHeld = false
}

/// 显示画面的一方。换播放器时由它保证新画面出来之前旧画面不撤。
@MainActor
public protocol PlayerSurface: AnyObject {
    func show(_ player: AVPlayer?)
    /// 直播不经过 AVPlayer，直接给一层画面
    func show(live layer: CALayer)
}

/// 固定三个播放器轮流用：上一条、当前条、下一条。刷再多也不新建，内存不涨。
/// 界面只跟着 `rate` 和 `boost` 刷新，别的都不算。
@MainActor
@Observable
public final class PlayerPool {
    private final class Slot {
        var player = AVPlayer()
        var postID: String?
        var resumeAt: Double = 0
        var endObserver: NSObjectProtocol?
        weak var surface: PlayerSurface?
        /// 这条视频的声音。播放器只放画面，换速度才不会顿（见 SoundTrack）。
        /// nil 是声音仍由播放器自己出：直播、图集配乐、音轨读不了的
        var sound: SoundTrack?
        /// 声音归谁出还没定。定下来之前不开播：播到一半再关播放器的音轨，真机上会卡
        var settling: Task<Void, Never>?
        /// 声音正自己走着时间，画面停在一边（见 setAway）
        var leads = false
        var time: Double { leads ? sound?.time ?? 0 : player.currentTime().seconds }
    }

    public let clock = PlaybackClock()
    @ObservationIgnored public private(set) var currentID: String?
    /// 播完一遍时调用。返回 true 表示外面已经处理（听抖音在用），否则往下走
    @ObservationIgnored public var onFinish: (() -> Bool)?
    /// 看视频时播完一遍：开了自动播放就翻下一条，返回 true 表示翻了，否则循环播放
    @ObservationIgnored public var onReachEnd: (() -> Bool)?
    /// 用户暂停或继续了，画面上的播放标记跟着变
    @ObservationIgnored public var onPause: ((Bool) -> Void)?
    public var rate: Float = 1 { didSet { if rate != oldValue { rateChanged() } } }
    /// 长按加速时临时盖过 `rate`
    public var boost: Float? { didSet { if boost != oldValue { rateChanged() } } }

    private var effectiveRate: Float { boost ?? rate }
    private func rateChanged() {
        guard let s = slot(currentID) else { return }
        // 小窗里暂停再播，用的是这个速度
        s.player.defaultRate = effectiveRate
        if s.leads, !userPaused { s.sound?.lead(at: nil, rate: effectiveRate) }
        guard s.player.rate > 0 else { return }
        s.player.rate = effectiveRate
        danmaku { $0.toggled(s.player.currentTime().seconds, playing: true, rate: Double(effectiveRate)) }
    }

    private let slots = [Slot(), Slot(), Slot()]
    @ObservationIgnored private var posts: [String: Post] = [:]
    @ObservationIgnored private var tracks: [String: DanmakuTrack] = [:]
    private let danmakuViews = NSMapTable<NSString, DanmakuView>.strongToWeakObjects()
    @ObservationIgnored private lazy var slides = SlideShow(clock: clock)
    private let galleries = NSMapTable<AnyObject, NSString>.weakToStrongObjects()
    @ObservationIgnored private var positions: [String: Double] = [:]
    @ObservationIgnored private var ticker: (AVPlayer, Any)?
    @ObservationIgnored private var status: NSKeyValueObservation?
    @ObservationIgnored private var switching: Task<Void, Never>?
    @ObservationIgnored private var stalled: Task<Void, Never>?
    /// 流里的直播：同时只连当前这一间
    @ObservationIgnored private lazy var live = LivePlayer()
    @ObservationIgnored private var tuning: Task<Void, Never>?
    private func tune(_ room: LiveRoom?) {
        tuning?.cancel()
        tuning = nil
        guard let room else { live.close(); return }
        tuning = Task { [weak self] in
            // 只是划过去的不连
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled, let self, !self.suspended { await self.live.open(room) }
        }
    }
    @ObservationIgnored private var userPaused = false
    /// 界面不在前面（进了别的页、切到后台）
    @ObservationIgnored private var isCovered = false
    @ObservationIgnored private var suspended: Bool { isCovered && !listens }
    /// 「听」的页面在前面：别的页盖住了、回了桌面都接着放
    @ObservationIgnored public var listens = false {
        didSet {
            guard listens != oldValue else { return }
            if !listens { setAway(false) }
            slots.forEach { $0.player.preventsDisplaySleepDuringVideoPlayback = !listens }
            if isCovered { suspensionChanged() }
            relevel()
        }
    }
    /// 听的时候一律用最低画质：画面就那么一块，高清下得慢，回了桌面会断断续续。记着是哪几条，回去看的时候改回来
    @ObservationIgnored private var lightened: Set<String> = []

    private func lightest(_ post: Post) -> Int? {
        guard post.live == nil, !post.isGallery, post.qualities.count > 1, DYVideoQuality.override(for: post.id) == nil else { return nil }
        return post.qualities.compactMap { if case .lines(let n) = $0 { n } else { nil } }.min()
    }

    /// 进来和离开时画质不一样，都重新加载
    private func relevel() {
        if !listens {
            lightened.forEach { DYVideoQuality.setOverride(nil, for: $0) }
            lightened = []
        }
        let near = slots.filter { $0.postID != currentID }.compactMap { s in s.postID.flatMap { posts[$0] } }
        for s in slots where s.postID != nil && s.postID != currentID { release(s) }
        if let id = currentID, let post = posts[id], post.qualities.count > 1 { reload() }
        near.forEach(load)
    }

    /// 现在这条从原处重新加载
    private func reload() {
        guard let id = currentID, let post = posts[id], let s = slot(id), post.live == nil, !post.isGallery else { return }
        let at = s.time, paused = userPaused, surface = s.surface
        leave(id)
        release(s)
        currentID = nil
        positions[id] = at
        focus(post)
        if paused { pause() }
        if let surface { attach(surface, to: id) }
    }

    public init() {
        AweMute.apply()
        for s in slots { configure(s.player) }
        mutedApplied = AweMute.isMuted
        live.setMuted(mutedApplied)
        // 设置里开关静音 / 按音量键解除静音：所有播放器跟着切
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.applyMute() }
        }
        #if DEBUG
        SoundTrack.log = { DYLiveModel.log("DDSOUND " + $0) }
        #endif
    }

    @ObservationIgnored private var mutedApplied = false

    private func applyMute() {
        let muted = AweMute.isMuted
        guard muted != mutedApplied else { return }
        mutedApplied = muted
        for s in slots { s.player.isMuted = muted }
        live.setMuted(muted)
    }

    deinit {
        DYStreamStore.shared.setKept(nil, owner: ObjectIdentifier(self))
    }

    private func configure(_ p: AVPlayer) {
        // 等缓冲再播，变速时才不会一帧一帧地卡（不自动等的话 2 倍下喂不上数据就卡）
        p.automaticallyWaitsToMinimizeStalling = true
        p.actionAtItemEnd = .none
        // 声音在播放器里自己出，投屏只给画面会没声音
        p.allowsExternalPlayback = false
        p.preventsDisplaySleepDuringVideoPlayback = !listens
        p.isMuted = AweMute.isMuted
    }

    // MARK: 选片

    /// 翻到了这一条。已经备好时只是一次 play()，滚动途中调用也不会掉帧。
    public func focus(_ post: Post) {
        guard currentID != post.id else { return }
        let previous = currentID
        leave(previous)
        currentID = post.id
        posts[post.id] = post
        if slot(post.id) == nil, !slots.contains(where: { $0.postID == nil }),
           let victim = slots.first(where: { $0.postID != previous }) { release(victim) }
        load(post)
        enter(post)
    }

    /// 停稳之后调用：把紧挨着的条备好（按优先级，最多两条），其余的放掉。
    public func prepare(near: [Post]) {
        guard let currentID else { return }
        let near = near.prefix(2).filter { $0.id != currentID }
        let ids = Set(near.map(\.id) + [currentID])
        near.forEach { posts[$0.id] = $0 }
        DYStreamStore.shared.setKept(ids, owner: ObjectIdentifier(self))
        DYStreamStore.shared.setNext(near.map(\.id))
        for s in slots where s.postID.map({ !ids.contains($0) }) ?? false { release(s) }
        near.forEach(load)
        posts = posts.filter { ids.contains($0.key) }
        tracks = tracks.filter { ids.contains($0.key) }
    }

    /// 一条都不留（离开这一页时）
    public func stop() {
        leave(currentID)
        currentID = nil
        slots.forEach(release)
        DYStreamStore.shared.setKept(nil, owner: ObjectIdentifier(self))
    }

    public func attach(_ surface: PlayerSurface, to id: String) {
        if posts[id]?.live != nil { if id == currentID { surface.show(live: live.layer) }; return }
        guard let s = slot(id) else { surface.show(nil); return }
        // 画面只能归一边：这块以前给过别条的，或者这条以前在别处的，都先放手
        for o in slots where o !== s && o.surface === surface { o.surface = nil }
        if let old = s.surface, old !== surface { old.show(nil) }
        s.surface = surface
        surface.show(isAway ? nil : s.player)
    }

    // MARK: 图集

    public func attach(_ gallery: GallerySurface, to id: String) {
        galleries.setObject(id as NSString, forKey: gallery)
        if id == currentID, clock.pageCount > 0, slides.surface !== gallery { slides.attach(gallery) }
    }

    private func gallery(_ id: String) -> GallerySurface? {
        galleries.keyEnumerator().allObjects.first { galleries.object(forKey: $0 as AnyObject) == id as NSString } as? GallerySurface
    }

    /// 手指开始翻图，或翻到了别的一张
    public func turned(_ gallery: GallerySurface, to page: Int?) {
        guard slides.surface === gallery else { return }
        slides.hold(at: page)
    }

    /// 在玻璃条上横着拖
    public func show(page: Int) {
        guard clock.pageCount > 0 else { return }
        let page = min(max(page, 0), clock.pageCount - 1)
        guard page != clock.page else { return }
        slides.hold(at: page)
        slides.surface?.turn(to: page, animated: false)
    }

    // MARK: 弹幕

    public func attach(_ view: DanmakuView, to id: String) {
        danmakuViews.setObject(view, forKey: id as NSString)
        view.track = tracks[id]
        if id == currentID { danmaku { $0.toggled(clock.time, playing: isRolling, rate: Double(effectiveRate)) } }
    }

    /// 发到当前这一秒，成功后马上出现在自己屏幕上
    public func sendDanmaku(_ text: String) async throws {
        guard let id = currentID, let post = posts[id] else { return }
        let at = clock.time
        let sent = try await AweClient.shared.sendDanmaku(text, on: post, at: at)
        tracks[id]?.add(own: DYDanmaku(id: sent, text: text, offset: (currentID == id ? clock.time : at) + 0.3))
    }

    private var isRolling: Bool { slot(currentID)?.player.timeControlStatus == .playing }
    private func danmaku(_ body: (DanmakuView) -> Void) {
        guard let id = currentID, let v = danmakuViews.object(forKey: id as NSString), v.track != nil, v.track === tracks[id] else { return }
        body(v)
    }

    private func slot(_ id: String?) -> Slot? { id.flatMap { id in slots.first { $0.postID == id } } }

    private func load(_ post: Post) {
        guard slot(post.id) == nil, let item = makeItem(post) else { return }
        guard let s = slots.first(where: { $0.postID == nil }) else { return }
        s.postID = post.id
        s.resumeAt = positions[post.id] ?? 0
        install(item, in: s)
        if post.live == nil, !post.isGallery { settle(item, in: s) }
        if s.resumeAt > 1 { s.player.seek(to: CMTime(seconds: s.resumeAt, preferredTimescale: 600)) }
        s.surface?.show(nil)
    }

    private func makeItem(_ post: Post) -> AVPlayerItem? {
        guard post.live == nil else { return nil }
        let asset: AVURLAsset
        if post.isGallery {
            guard let s = post.raw.musicURL, let url = URL(string: s) else { return nil }
            asset = DYMedia.asset(url)
        } else {
            guard let s = post.raw.play, let url = URL(string: s) else { return nil }
            if listens, let low = lightest(post) { DYVideoQuality.setOverride(low, for: post.id); lightened.insert(post.id) }
            asset = DYStream.asset(for: post.raw, remote: url)
        }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 8
        // 变速保音高，用偏语音、低失真的算法（.spectral 在 1.5/2 倍会发飘）。只设一次，别跟着 rate 改——改算法也会停 timebase
        item.audioTimePitchAlgorithm = .timeDomain
        return item
    }

    private func install(_ item: AVPlayerItem, in s: Slot) {
        if let o = s.endObserver { NotificationCenter.default.removeObserver(o) }
        s.endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self, weak s] _ in
            MainActor.assumeIsolated {
                guard let self, let s, s.postID == self.currentID, !s.leads else { return }
                self.finished(s)
            }
        }
        s.player.replaceCurrentItem(with: item)
    }

    /// 放完一遍：外面不管就从头再来
    private func finished(_ s: Slot) {
        if onFinish?() == true { return }
        if s.leads { s.sound?.lead(at: 0, rate: effectiveRate); return }
        if onReachEnd?() == true { return }
        s.player.seek(to: .zero)
        s.player.rate = effectiveRate
    }

    /// 小窗里当前这条放完：在同一个播放器里换成下一条，小窗不中断。只给视频用。
    /// 小窗绑死在当前这个 AVPlayer 的图层上，所以不能像平时那样切到别的槽，只能原地换片。
    public func pipAdvance(to next: Post) {
        guard next.live == nil, !next.isGallery,
              let oldID = currentID, let s = slot(oldID),
              let item = makeItem(next) else { return }
        // 下一条若预热在别的槽里，先撤掉，腾给小窗这个播放器
        for o in slots where o !== s && o.postID == next.id { release(o) }
        // 收掉当前条的观察，但不停这个播放器（小窗继续显示它）
        switching?.cancel(); switching = nil
        boost = nil
        if let (p, t) = ticker { p.removeTimeObserver(t); ticker = nil }
        status = nil
        stalled?.cancel()
        rejoining?.cancel()
        pacing?.cancel()
        silence(s)
        danmakuViews.object(forKey: oldID as NSString)?.toggled(clock.time, playing: false, rate: 1)
        positions[oldID] = nil

        // 原地换片
        s.postID = next.id
        s.resumeAt = 0
        install(item, in: s)

        // 成为当前条
        currentID = next.id
        posts[next.id] = next
        userPaused = false
        clock.time = 0
        clock.duration = next.duration
        clock.isPaused = false
        clock.quality = DYVideoQuality.override(for: next.id).map(Quality.lines) ?? .auto
        clock.pendingQuality = nil
        DYStreamStore.shared.activate(next.id, at: 0)
        let track = tracks[next.id] ?? DanmakuTrack(next)
        tracks[next.id] = track
        danmakuViews.object(forKey: next.id as NSString)?.track = track
        watch(s, next)
        settle(item, in: s)   // 画面就绪后开播
    }

    /// 定下这一条的声音归谁出，定下来才开播
    private func settle(_ item: AVPlayerItem, in s: Slot) {
        s.settling = Task { [weak self, weak s] in
            let sound = await Self.separateSound(of: item, at: s?.resumeAt ?? 0)
            guard let self, let s, !Task.isCancelled, s.player.currentItem === item else { return }
            s.sound = sound
            s.settling = nil
            if s.postID == self.currentID, !self.userPaused, !self.suspended { self.start(s) }
        }
    }

    /// 能自己读这条的音轨，就把播放器里的音轨关掉，返回出声的那一路；读不了返回 nil，声音仍由播放器出。
    /// 只能在开播前做
    private static func separateSound(of item: AVPlayerItem, at start: Double) async -> SoundTrack? {
        // 不再把音轨从播放器里分出来：分离会在接/拔耳机（路由变化）时让被关的音轨复活，和分离出的那路一起响成回声。
        // 变速不卡改由 setRate(_:time:atHostTime:) 保证（见 glide）。只等画面就绪，声音一直由播放器自己出
        _ = await ready(item, timeout: 30)
        return nil
    }

    private func silence(_ s: Slot) {
        s.sound?.stop()
        s.sound = nil
        s.leads = false
        s.settling?.cancel()
        s.settling = nil
    }

    private func release(_ s: Slot) {
        if let o = s.endObserver { NotificationCenter.default.removeObserver(o); s.endObserver = nil }
        silence(s)
        s.player.pause()
        s.player.replaceCurrentItem(with: nil)
        s.surface?.show(nil)
        s.surface = nil
        s.postID = nil
    }

    // MARK: 当前条

    private func enter(_ post: Post) {
        userPaused = false
        clock.time = positions[post.id] ?? 0
        clock.duration = post.live == nil && !post.isGallery ? post.duration : 0
        clock.isPaused = false
        clock.quality = DYVideoQuality.override(for: post.id).map(Quality.lines) ?? .auto
        clock.pendingQuality = nil
        if post.isGallery, post.live == nil {
            slides.enter(post.images.count, on: gallery(post.id))
            if !suspended { slides.run(true) }
        }
        if let room = post.live { if !suspended { tune(room) }; return }
        guard let s = slot(post.id) else { return }
        if !post.isGallery {
            DYStreamStore.shared.activate(post.id, at: clock.time)
            let track = tracks[post.id] ?? DanmakuTrack(post)
            tracks[post.id] = track
            danmakuViews.object(forKey: post.id as NSString)?.track = track
        }
        watch(s, post)
        if !suspended { start(s) }
    }

    private func leave(_ id: String?) {
        switching?.cancel(); switching = nil
        boost = nil
        if let (p, t) = ticker { p.removeTimeObserver(t); ticker = nil }
        status = nil
        stalled?.cancel()
        if clock.pageCount > 0 { slides.leave() }
        if let id, posts[id]?.live != nil { tune(nil); return }
        guard let id, let s = slot(id) else { return }
        rejoining?.cancel()
        pacing?.cancel()
        // 短视频划回来从头看；长的接着看
        let t = s.time
        s.player.pause()
        s.sound?.stop()
        let led = s.leads
        s.leads = false
        danmakuViews.object(forKey: id as NSString)?.toggled(clock.time, playing: false, rate: 1)
        if t.isFinite, clock.duration > 60, t < clock.duration - 5 {
            positions[id] = t
            if led { s.player.seek(to: CMTime(seconds: t, preferredTimescale: 600)) }
        } else {
            positions[id] = nil
            if posts[id]?.live == nil { s.player.seek(to: .zero) }
        }
    }

    private func watch(_ s: Slot, _ post: Post) {
        let id = post.id, player = s.player, streamed = post.live == nil && !post.isGallery
        let token = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.currentID == id, self.slot(id)?.leads != true, let item = player.currentItem else { return }
                let now = t.seconds
                // 图集里放的是配乐，进度按第几张算
                guard post.live != nil || !post.isGallery else { return }
                if !self.isSeeking { self.clock.time = now }
                let d = item.duration.seconds
                if d.isFinite, d > 0, abs(d - self.clock.duration) > 0.05 { self.clock.duration = d }
                guard streamed else { return }
                DYStreamStore.shared.setPlayhead(id, now)
                if let r = item.loadedTimeRanges.map(\.timeRangeValue).first(where: { $0.containsTime(t) }) {
                    DYStreamStore.shared.setBuffered(id, r.end.seconds - now)
                }
                guard !self.isSeeking, DanmakuSettings.shared.isOn else { return }
                // 只是划过去的不拉
                if now > 0.4 { self.tracks[id]?.need(at: now) }
                self.danmaku { $0.sync(now, playing: self.isRolling, rate: Double(self.effectiveRate)) }
            }
        }
        ticker = (player, token)
        status = player.observe(\.timeControlStatus, options: [.initial]) { [weak self] p, _ in
            let waiting = p.timeControlStatus == .waitingToPlayAtSpecifiedRate
            Task { @MainActor in
                guard let self, self.currentID == id else { return }
                self.clock.isWaiting = waiting
                if waiting, streamed { self.resumeWhenReady(id, p) }
            }
        }
    }

    /// 停下来等数据时，播放器不再报进度，下载那边以为缓冲还够就不往下给，播放器又嫌不够不肯放，两边互相等。
    /// 这段时间由这里报真实的缓冲，够放几秒就直接接着放
    private func resumeWhenReady(_ id: String, _ player: AVPlayer) {
        stalled?.cancel()
        stalled = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, self.currentID == id, player.timeControlStatus == .waitingToPlayAtSpecifiedRate, let item = player.currentItem else { return }
                let now = player.currentTime(), end = item.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(now) }?.end.seconds ?? now.seconds
                DYStreamStore.shared.setBuffered(id, end - now.seconds)
                if end - now.seconds > 3 || end > item.duration.seconds - 0.5 { player.playImmediately(atRate: self.effectiveRate); return }
            }
        }
    }

    private func start(_ s: Slot) {
        // 声音归谁出还没定，定下来会再来一次
        guard s.settling == nil else { return }
        DispatchQueue.global(qos: .userInitiated).async { AudioSession.activate() }
        s.player.defaultRate = effectiveRate
        if s.leads || isAway, s.sound != nil {
            rejoining?.cancel()
            lead(s, from: s.leads ? nil : clock.time)
            if !isAway { rejoin(s) }
            return
        }
        s.player.rate = effectiveRate
        if let timebase = s.player.currentItem?.timebase { s.sound?.follow(timebase) }
    }

    public func togglePause() { userPaused ? resume() : pause() }

    public func pause() {
        userPaused = true
        clock.isPaused = true
        onPause?(true)
        if clock.pageCount > 0 { slides.run(false) }
        guard let s = slot(currentID) else { return }
        halt(s)
    }

    private func halt(_ s: Slot) {
        rejoining?.cancel()
        s.player.pause()
        if s.leads { s.sound?.lead(at: nil, rate: 0); pacing?.cancel(); clock.time = s.time }
        danmaku { $0.toggled(s.time, playing: false, rate: Double(effectiveRate)) }
    }

    public func resume() {
        userPaused = false
        clock.isPaused = false
        onPause?(false)
        if clock.pageCount > 0, !suspended { slides.resume() }
        if listens { AudioSession.reactivate() }
        if !suspended, let s = slot(currentID) { start(s) }
    }

    /// 在系统小窗里按过暂停或播放，回来跟上
    public func matchPlayer() {
        guard !suspended, let s = slot(currentID), !s.leads, s.settling == nil else { return }
        let stopped = s.player.rate == 0
        guard stopped != userPaused else { return }
        userPaused = stopped
        clock.isPaused = stopped
        onPause?(stopped)
    }

    // MARK: 回桌面接着听

    @ObservationIgnored private var isAway = false
    @ObservationIgnored private var pacing: Task<Void, Never>?
    @ObservationIgnored private var rejoining: Task<Void, Never>?

    /// 听着的时候回了桌面，或者回来了。系统会停掉只有画面的播放器，所以走的时候画面摘掉、声音自己走时间；
    /// 回来时画面追上声音，再一起走
    public func setAway(_ on: Bool) {
        let on = on && listens
        guard isAway != on else { return }
        isAway = on
        SoundTrack.stayOpen(on)
        rejoining?.cancel()
        guard let s = slot(currentID), posts[s.postID ?? ""]?.isGallery == false else { return }
        if on {
            if s.sound != nil, !s.leads, !userPaused { lead(s, from: s.player.currentTime().seconds) }
            if s.leads { s.player.pause() } else { s.player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible }
            s.surface?.show(nil)
        } else {
            s.surface?.show(s.player)
            if s.leads { rejoin(s) }
        }
    }

    /// 声音自己走，这里只看着它走到哪了
    private func lead(_ s: Slot, from time: Double?) {
        guard let sound = s.sound, let id = s.postID else { return }
        s.leads = true
        sound.lead(at: time, rate: userPaused ? 0 : effectiveRate)
        pacing?.cancel()
        pacing = Task { [weak self, weak s] in
            while true {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, let s, s.leads, self.currentID == id, s.sound === sound else { return }
                let now = sound.time
                self.clock.time = now
                if let d = s.player.currentItem?.duration.seconds, d.isFinite, d > 0, abs(d - self.clock.duration) > 0.05 { self.clock.duration = d }
                DYStreamStore.shared.setPlayhead(id, now)
                if self.clock.duration > 0, now >= self.clock.duration - 0.05 { self.finished(s) }
            }
        }
    }

    /// 画面先跳到前面一点停着，等声音走到那儿再一起走
    private func rejoin(_ s: Slot) {
        guard let sound = s.sound, let id = s.postID else { return }
        rejoining = Task { [weak self, weak s] in
            guard let self, let s else { return }
            @MainActor func holds() -> Bool {
                guard !Task.isCancelled, self.currentID == id else { return false }
                return s.leads && s.sound === sound
            }
            let pausedNow = self.userPaused, rate = Double(self.effectiveRate)
            let target = sound.time + (pausedNow ? 0 : 0.5 * rate)
            await s.player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            guard holds() else { return }
            if !pausedNow {
                let gap = (target - sound.time) / rate
                if gap > 0 { try? await Task.sleep(for: .seconds(min(gap, 1))) }
                guard holds() else { return }
                s.player.rate = self.effectiveRate
                // 真走起来了才把声音交回去
                for _ in 0..<100 where s.player.timeControlStatus != .playing { try? await Task.sleep(for: .milliseconds(10)) }
                guard holds() else { return }
            }
            self.pacing?.cancel()
            s.leads = false
            if pausedNow { sound.stop() } else if let timebase = s.player.currentItem?.timebase { sound.follow(timebase) }
        }
    }

    /// 界面被盖住或回到前面。用户自己暂停的，回来仍是暂停
    public func setSuspended(_ on: Bool) {
        guard isCovered != on else { return }
        let was = suspended
        isCovered = on
        if suspended != was { suspensionChanged() }
    }

    private func suspensionChanged() {
        let on = suspended
        if let id = currentID, let room = posts[id]?.live { tune(on ? nil : room); return }
        if clock.pageCount > 0, on || !userPaused { slides.run(!on) }
        guard let s = slot(currentID) else { return }
        if on { halt(s) } else if !userPaused { start(s) }
    }

    // MARK: 进度

    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var seekTarget: Double?

    /// 拖动中连续调用：上一次跳完才跳下一次，只追最新的位置
    public func scrub(to seconds: Double, final: Bool) {
        clock.time = seconds
        seekTarget = seconds
        if final, let id = currentID { DYStreamStore.shared.noteSeek(id); DYStreamStore.shared.setPlayhead(id, seconds) }
        danmaku { $0.seek(seconds, playing: false, rate: Double(effectiveRate)) }
        if let s = slot(currentID), s.leads {
            rejoining?.cancel()
            if final { s.sound?.lead(at: seconds, rate: userPaused ? 0 : effectiveRate); if !isAway { rejoin(s) } }
            return
        }
        guard !isSeeking else { return }
        isSeeking = true
        chase(final: final)
    }

    private func chase(final: Bool) {
        guard let t = seekTarget, let s = slot(currentID) else { isSeeking = false; return }
        seekTarget = nil
        let tol = CMTime(seconds: final ? 0.1 : 0.4, preferredTimescale: 600)
        s.player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.seekTarget != nil { self.chase(final: final) } else { self.isSeeking = false }
            }
        }
    }

    // MARK: 切清晰度

    /// 新清晰度在后台的播放器里备好、跳到同一时间，再整个换上。备好之前旧画面照常播。
    public func setQuality(_ q: Quality) {
        guard let id = currentID, let post = posts[id], let s = slot(id), post.live == nil, !post.isGallery,
              q != clock.quality || clock.pendingQuality != nil else { return }
        switching?.cancel()
        guard q != clock.quality else { clock.pendingQuality = nil; return }
        let before = DYVideoQuality.override(for: id)
        if case .lines(let n) = q { DYVideoQuality.setOverride(n, for: id) } else { DYVideoQuality.setOverride(nil, for: id) }
        guard let item = makeItem(post) else { return }
        clock.pendingQuality = q
        switching = Task { [weak self] in
            let next = AVPlayer(playerItem: item)
            self?.configure(next)
            next.isMuted = true
            @MainActor func giveUp() {
                DYVideoQuality.setOverride(before, for: id)
                guard let self, self.currentID == id else { return }
                self.clock.pendingQuality = nil
                // 旧的也断了数据：两份抢着下的时候它不会再自己接上
                if !Task.isCancelled, s.postID == id, s.player.timeControlStatus == .waitingToPlayAtSpecifiedRate { self.reload() }
            }
            guard await Self.ready(item, timeout: 10) else { return giveUp() }
            // 多跳一点：准备期间旧画面还在走
            let target = CMTime(seconds: s.time + (self?.isRunning(s) == true ? 0.6 : 0), preferredTimescale: 600)
            await next.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            let deadline = Date().addingTimeInterval(10)
            while !item.isPlaybackLikelyToKeepUp, Date() < deadline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(60)) }
            guard !Task.isCancelled, let self, self.currentID == id, s.postID == id, item.isPlaybackLikelyToKeepUp else { return giveUp() }
            // 缓冲够了再把声音分出来：先关音轨的话，停着的播放器一直备不好
            let sound = await Self.separateSound(of: item, at: target.seconds)
            if self.isRunning(s) {
                // 等旧画面走到同一帧附近再换，声音和画面都接得上
                let gap = (item.currentTime().seconds - s.time) / Double(max(self.effectiveRate, 0.5))
                if gap > 0.02 { try? await Task.sleep(for: .seconds(min(gap, 1.2))) }
            }
            guard !Task.isCancelled, self.currentID == id, s.postID == id else { return giveUp() }
            self.swap(next, sound, into: s, post: post)
            self.clock.quality = q
            self.clock.pendingQuality = nil
        }
    }

    private func isRunning(_ s: Slot) -> Bool { s.leads ? !userPaused : s.player.rate > 0 }

    private func swap(_ next: AVPlayer, _ sound: SoundTrack?, into s: Slot, post: Post) {
        let old = s.player
        let playing = isRunning(s) && !userPaused && !suspended
        clock.time = s.time
        rejoining?.cancel()
        if let (p, t) = ticker { p.removeTimeObserver(t); ticker = nil }
        if let o = s.endObserver { NotificationCenter.default.removeObserver(o); s.endObserver = nil }
        silence(s)
        next.isMuted = AweMute.isMuted
        s.player = next
        s.sound = sound
        if let item = next.currentItem { install(item, in: s) }
        if playing { start(s) }
        s.surface?.show(isAway ? nil : next)
        old.pause()
        old.replaceCurrentItem(with: nil)
        watch(s, post)
    }

    private static func ready(_ item: AVPlayerItem, timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !Task.isCancelled {
            if item.status == .readyToPlay { return true }
            if item.status == .failed { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

/// 默认清晰度，Wi-Fi 和蜂窝分开存
public enum QualityPreference {
    public static let choices: [Quality] = [.auto, .lines(1080), .lines(720), .lines(540)]
    public static subscript(cellular cellular: Bool) -> Quality {
        get { DYVideoQuality.stored(cellular: cellular).target.map(Quality.lines) ?? .auto }
        set {
            var raw = DYVideoQuality.auto.rawValue
            if case .lines(let n) = newValue { raw = String(n) }
            UserDefaults.standard.set(raw, forKey: cellular ? DYVideoQuality.cellularKey : DYVideoQuality.wifiKey)
        }
    }
}
