// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import SwiftUI

/// 一条可以上下划的作品流：推荐、关注、某个人的作品、搜索结果都用它。
@MainActor
@Observable
final class FeedModel: Hashable {
    nonisolated static func == (a: FeedModel, b: FeedModel) -> Bool { a === b }
    nonisolated func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }

    enum Phase: Equatable { case loading, ready, empty, needsLogin, failed(String) }

    private(set) var posts: [Post]
    private(set) var phase: Phase
    private(set) var index = 0
    var current: Post? { posts.indices.contains(index) ? posts[index] : nil }

    @ObservationIgnored let pool = PlayerPool()
    /// 推荐流的竖屏穿插候选池（只有推荐流有）
    @ObservationIgnored var mix: PortraitMixQueue?
    @ObservationIgnored private let fetch: (String?) async throws -> ([Post], String?)
    @ObservationIgnored private var cursor: String?
    private(set) var hasMore = true
    @ObservationIgnored private var loading = false
    /// 换账号时加一，之前发出去的请求回来就不要了
    @ObservationIgnored private var epoch = 0
    /// 没看完的留到下次启动接着看
    @ObservationIgnored private var resumes = false
    /// 界面要刷新列表时调用（重新拉取 / 插入 / 删除）
    @ObservationIgnored var onChange: ((_ reset: Bool) -> Void)?

    /// 宽屏上打开就带着正文和评论，看图文笔记用
    @ObservationIgnored var opensDetail = false

    /// 这条流叫什么，听的时候写在上面
    @ObservationIgnored var name = "这一条"
    /// 有看视频的页面放着它
    @ObservationIgnored var isShown = false

    /// 往前或往后翻一条
    @ObservationIgnored var onStep: ((Int) -> Void)?
    /// 把放大的画面还原
    @ObservationIgnored var onUnzoom: (() -> Void)?

    init(posts: [Post] = [], start: Int = 0, cursor: String? = nil, hasMore: Bool = true,
         fetch: @escaping (String?) async throws -> ([Post], String?)) {
        self.posts = posts
        self.fetch = fetch
        self.cursor = cursor
        self.hasMore = hasMore
        index = start
        phase = posts.isEmpty ? .loading : .ready
    }

    static func recommended(_ client: AweClient) -> FeedModel {
        #if DEBUG
        // 放一个本地测试视频：量声音用
        if let path = ProcessInfo.processInfo.environment["AWE_FILE"], !path.isEmpty {
            let posts = path.split(separator: ",").map { Post.file(URL(fileURLWithPath: String($0)), duration: 60) }
            return FeedModel(posts: posts, hasMore: false) { _ in ([], nil) }
        }
        // 调试图文用：多拉几批，只留图文
        if let kind = ProcessInfo.processInfo.environment["AWE_GALLERY"], !kind.isEmpty {
            // live：只要带实况短片的
            let fits: @Sendable (Post) -> Bool = { $0.isGallery && (kind != "live" || $0.clips.contains { $0 != nil }) }
            return FeedModel { _ in
                // 直接给作品 ID，逗号隔开
                if kind.count > 10 {
                    var out: [Post] = []
                    for id in kind.split(separator: ",") { if let p = try? await client.post(String(id)) { out.append(p) } }
                    print("DDGALLERY found \(out.count)")
                    return (out, nil)
                }
                // 推荐流里没有图文，从这些作者的主页里找
                var out: [Post] = [], n = 0
                // 一批作者里可能一个发图文的都没有，多找几批
                for _ in 0..<(kind == "live" ? 10 : 5) where out.count < (kind == "live" ? 2 : 4) {
                    let authors = try await client.recommended().map(\.author)
                    await withTaskGroup(of: [Post].self) { g in
                        for a in authors { g.addTask { (try? await client.posts(of: a, nil))?.items ?? [] } }
                        for await more in g { n += more.count; out += more.filter(fits).prefix(2) }
                    }
                }
                print("DDGALLERY found \(out.count)/\(n) " + out.map { "\($0.id):\($0.images.count)/\($0.clips.compactMap { $0 }.count)" }.joined(separator: " "))
                return (out, "more")
            }
        }
        #endif
        // 推荐没有游标，每次请求都是新的一批。按竖屏比例三档穿插（与主线一致）
        let mix = PortraitMixQueue()
        let m = FeedModel(posts: Resume.load()) { _ in
            // 接口会把看过的又给回来，去掉；并行预拉几批，别让首屏串行等 8 次网络往返
            var out: [Post] = []
            var backlog: [Post] = []
            var last: [Post] = []
            let freshnessOn = AweFeedFreshness.maxAge != nil
            for round in 0..<2 {
                // 首批够 4 条就先把画面撑起来，剩下的交给翻页补齐
                if round > 0, out.count >= 4 { break }
                let n = round == 0 ? (freshnessOn ? 2 : 3) : 2
                let batches = await withTaskGroup(of: (Int, [Post]).self) { g in
                    for i in 0..<n { g.addTask { (i, (try? await client.recommended()) ?? []) } }
                    var res: [(Int, [Post])] = []
                    for await item in g { res.append(item) }
                    return res.sorted { $0.0 < $1.0 }.flatMap(\.1)
                }
                var uniq: [Post] = []
                var ids = Set<String>()
                for p in batches where ids.insert(p.id).inserted { uniq.append(p) }
                if uniq.isEmpty { continue }
                last = uniq
                let fresh = uniq.filter { !Seen.contains($0) }
                if fresh.isEmpty { backlog += uniq; continue }
                let need = max(10 - out.count, 4)
                let taken = mix.enqueue(fresh, limit: need)
                out += taken
                let chosen = Set(taken.map(\.id))
                backlog += fresh.filter { !chosen.contains($0.id) }
                backlog += uniq.filter { Seen.contains($0) }
                if out.count >= 10 { break }
            }
            // 连拉几页都凑不齐比例时放宽，别让列表断粮；池里剩下的也照原顺序补出来
            if out.count < 10 {
                out += mix.take(10 - out.count, relaxed: true)
            }
            // 实在凑不齐：优先没看过、按发布时间从新到旧，最后才放看过的，尽量不重复
            if out.count < 10 {
                var seen = Set(out.map(\.id))
                let need = 10 - out.count
                let sorted = (backlog + last).sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
                out += sorted.filter { seen.insert($0.id).inserted }.prefix(need)
            }
            return (out, "more")
        }
        m.mix = mix
        m.resumes = true
        return m
    }

    static func following(_ client: AweClient) -> FeedModel {
        FeedModel { c in let p = try await client.following(c); return (p.items, p.next) }
    }

    static func live(_ client: AweClient) -> FeedModel {
        FeedModel { c in (try await client.livePosts(reset: c == nil), "more") }
    }

    static func nearby(_ client: AweClient) -> FeedModel {
        FeedModel { _ in
            guard let city = Locator.shared.city else { return ([], nil) }
            return (try await client.nearby(city), "more")
        }
    }

    func loadIfNeeded() async { if posts.isEmpty, phase != .needsLogin { await reload() } }

    func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if posts.isEmpty { phase = .loading }
        do {
            let r = try await fetch(nil)
            pool.stop()
            // 同一批里也会有重复的
            var seen = Set<String>()
            posts = r.0.filter { seen.insert($0.id).inserted }
            cursor = r.1
            hasMore = r.1 != nil
            index = 0
            phase = posts.isEmpty ? .empty : .ready
            onChange?(true)
        } catch is CancellationError {
        } catch AweError.needsLogin { phase = .needsLogin }
        catch { if posts.isEmpty { phase = .failed(error.localizedDescription) } }
    }

    /// 换了账号：正在看的这条照常放，后面的换成新账号的推荐
    func renew() async {
        guard !posts.isEmpty else { await reload(); return }
        epoch += 1
        let mine = epoch
        guard let r = try? await fetch(nil), mine == epoch else { return }
        let kept = posts.prefix(index + 1)
        var seen = Set(kept.map(\.id))
        posts = kept + r.0.filter { seen.insert($0.id).inserted }
        cursor = r.1
        hasMore = r.1 != nil
        onChange?(false)
    }

    func reset() {
        pool.stop()
        posts = []
        cursor = nil
        hasMore = true
        index = 0
        phase = .loading
        onChange?(true)
    }

    /// 从墙上点开某一条
    func start(at i: Int) { if posts.indices.contains(i) { index = i } }

    func loadMore() async {
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        let mine = epoch
        func append(_ incoming: [Post]) -> Bool {
            var seen = Set(posts.map(\.id))
            let added = incoming.filter { seen.insert($0.id).inserted }
            guard !added.isEmpty else { return false }
            posts += added
            onChange?(false)
            return true
        }
        // 候选池里还有按竖屏比例留着的作品，先放出来，不必等网络
        if let mix, mine == epoch {
            let cached = mix.take(10)
            if append(cached) { return }
        }
        guard let r = try? await fetch(cursor), mine == epoch else {
            // 网络失败但候选池里还有：放宽比例先垫上，别卡住
            if let mix, mine == epoch, append(mix.take(10, relaxed: true)) { return }
            return
        }
        // 推荐接口没有游标，只要还能返回就继续；空批/重复批不要永久关掉加载
        hasMore = r.1 != nil
        _ = append(r.0)
        cursor = r.1
    }

    /// 设置里开关「推荐里插入直播间」：关掉立即把当前条后面的直播拿掉并清候选池、补足视频；
    /// 打开则补两张直播卡到当前条后面，正在看的这条不动、不打断播放
    func applyLivePreference() {
        guard mix != nil else { return }
        if !AweFeedLive.isEnabled {
            mix?.removeLives()
            let kept = Array(posts.prefix(index + 1))
            var seen = Set(kept.map(\.id))
            let rest = posts.dropFirst(index + 1).filter { $0.live == nil && seen.insert($0.id).inserted }
            if rest.count != posts.count - index - 1 {
                posts = kept + rest
                onChange?(false)
            }
            if posts.count - index <= 6, hasMore { Task { await loadMore() } }
        } else {
            Task { await insertLivesAhead() }
        }
    }

    /// 设置里改了「推荐视频时效」：当前条之后的过期作品拿掉并清候选池、补足新视频
    func applyFreshnessPreference() {
        guard mix != nil else { return }
        mix?.removeStale()
        let kept = Array(posts.prefix(index + 1))
        var seen = Set(kept.map(\.id))
        let rest = posts.dropFirst(index + 1).filter { AweFeedFreshness.isFresh($0) && seen.insert($0.id).inserted }
        if rest.count != posts.count - index - 1 {
            posts = kept + rest
            onChange?(false)
        }
        if posts.count - index <= 6, hasMore { Task { await loadMore() } }
    }

    private func insertLivesAhead() async {
        let mine = epoch
        guard let batch = try? await AweClient.shared.recommended(), mine == epoch, AweFeedLive.isEnabled else { return }
        let existing = Set(posts.map(\.id))
        let lives = batch.filter { $0.live != nil && !existing.contains($0.id) }
        guard !lives.isEmpty else { return }
        posts.insert(contentsOf: Array(lives.prefix(2)), at: min(index + 2, posts.count))
        onChange?(false)
    }

    /// 设置里改了竖屏比例：当前条之后的重新排，当前这条不动
    func remixUpcoming() {
        guard let mix, index + 1 < posts.count else { return }
        let kept = Array(posts.prefix(index + 1))
        let upcoming = Array(posts.dropFirst(index + 1))
        let fresh = mix.remix(upcoming)
        var seen = Set(kept.map(\.id))
        posts = kept + fresh.filter { seen.insert($0.id).inserted }
        onChange?(false)
    }

    /// 翻过半页就算换到了那一条
    func moved(to i: Int) {
        guard posts.indices.contains(i) else { return }
        let forward = i >= index
        if i != index { index = i }
        pool.focus(posts[i])
        Seen.add(posts[i])
        AweClient.shared.reportWatching(posts[i], previousSeen: !forward)
    }

    /// 小窗里自动翻到第 i 条：换当前条、记看过、上报，但不滚动列表（列表在后台，回来时再对齐）
    func advancePiP(to i: Int) {
        guard posts.indices.contains(i) else { return }
        index = i
        pool.pipAdvance(to: posts[i])
        Seen.add(posts[i])
        AweClient.shared.reportWatching(posts[i], previousSeen: false)
        // 再往后备一条能播的视频，下次翻就绪
        var j = i + 1
        while posts.indices.contains(j), posts[j].isGallery || posts[j].live != nil { j += 1 }
        pool.prepare(near: posts.indices.contains(j) ? [posts[j]] : [])
        if posts.count - i <= 5, hasMore { Task { await loadMore() } }
    }

    /// 停稳了：备好前后两条，快到底了就接着拉
    func settled(near: [Int]? = nil) {
        guard current != nil else { return }
        pool.prepare(near: (near ?? [index + 1, index - 1]).filter(posts.indices.contains).map { posts[$0] })
        Places.prepare(Array(posts.dropFirst(index + 1).prefix(2)))
        if resumes { Resume.save(Array(posts.dropFirst(index + 1).filter { !Seen.contains($0) }.prefix(8))) }
        if posts.count - index <= 5 { Task { await loadMore() } }
    }

    func remove(_ post: Post) {
        guard let i = posts.firstIndex(of: post) else { return }
        posts.remove(at: i)
        if index >= posts.count { index = max(posts.count - 1, 0) }
        onChange?(false)
    }
}
