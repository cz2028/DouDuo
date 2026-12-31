// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Foundation
import Observation
import WebKit

/// 界面只跟这一层打交道：签名、原生请求、隐藏网页、登录票据都在里面。
@MainActor
@Observable
public final class AweClient {
    public static let shared = AweClient()

    public enum Session: Equatable { case unknown, guest, signedIn }
    public private(set) var session: Session = .unknown
    /// 自己的资料，登录后读一次
    public private(set) var me: Profile?
    /// 登录、退出或换号都会 +1，列表据此重新拉取
    public private(set) var generation = 0

    @ObservationIgnored let bridge = DouyinBridge()
    @ObservationIgnored private var lastReported: String?

    private init() {
        NotificationCenter.default.addObserver(forName: .aweSessionChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.sessionChanged() }
        }
        Task {
            #if DEBUG
            if !DebugInbox.isOn { await SessionKeeper.shared.start() }
            #else
            await SessionKeeper.shared.start()
            #endif
            await refreshSession()
        }
        #if DEBUG
        if DebugInbox.isOn { Task { DebugInbox.install() } }
        // 试接口：AWE_JS=脚本文件，跑完把返回打出来
        if let path = ProcessInfo.processInfo.environment["AWE_JS"], !path.isEmpty, let js = try? String(contentsOfFile: path, encoding: .utf8) {
            Task {
                try? await Task.sleep(for: .seconds(3))
                do { print("DDJS " + String(decoding: try await bridge.call(js, args: [:], attempts: 1), as: UTF8.self)) } catch { print("DDJS error \(error)") }
            }
        }
        #endif
    }

    // MARK: 账号

    private func refreshSession() async {
        #if DEBUG
        if DebugInbox.isOn { session = .signedIn; return }
        #endif
        session = await DYNativeCookies.loggedIn() ? .signedIn : .guest
        if session == .signedIn {
            // 上次的资料先顶上，打开自己的主页不用干等
            if me == nil, let d = UserDefaults.standard.data(forKey: Self.meKey), let u = try? JSONDecoder().decode(DYUser.self, from: d) { show(u) }
            await loadMe()
        } else { me = nil }
    }

    private func sessionChanged() async {
        DYNativeCookies.invalidate()
        bridge.reload()
        Resume.clear()
        Inbox.shared.reset()
        me = nil
        UserDefaults.standard.removeObject(forKey: Self.meKey)
        session = await DYNativeCookies.loggedIn() ? .signedIn : .guest
        generation += 1
        if session == .signedIn { await loadMe() }
    }

    /// 原生接口报「未登录」时核对一次：资料还读得到就是登录还在，只是这一下被拦或会话刚转。20 秒内不重复问
    @ObservationIgnored private var loginChecked = (at: Date.distantPast, ok: true)
    public func stillSignedIn() async -> Bool {
        if Date.now.timeIntervalSince(loginChecked.at) < 20 { return loginChecked.ok }
        let ok = (try? await bridge.selfProfile()) != nil
        loginChecked = (.now, ok)
        return ok
    }

    private static let meKey = "me.profile"
    private func show(_ u: DYUser) {
        me = Profile(u)
        // 作品列表要用这个 ID，记住了就不用再问一次
        bridge.selfSecCache = u.secUid
    }

    public func loadMe() async {
        guard let u = try? await bridge.selfProfile() else { return }
        show(u)
        UserDefaults.standard.set(try? JSONEncoder().encode(u), forKey: Self.meKey)
        // 把自己的 uid 交给私信，免得它还没从响应里学到时，自己发的消息被判成对方的
        if let uid = (me?.author.uid).flatMap({ UInt64($0) }) { DYNativeIM.shared.seedSelf(uid) }
        await SessionKeeper.shared.save()
    }

    /// 主页和搜索只有网页接口能用，第一次要现开一个隐藏网页。快要用到时先开好；只看视频不会开
    public func warmUp() { _ = bridge.web }

    /// 启动后后台登记游客 cookie，别等第一条推荐请求时再串行注册
    public static func warmUpGuest() { Task { await DYGuest.ensure() } }

    public nonisolated static func log(_ s: @autoclosure () -> String) { DYLiveModel.log(s()) }

    /// 从进程启动到现在的毫秒数，写进调试日志
    /// 带好请求头的媒体地址，给实况照片的短片用
    public static func mediaAsset(_ url: URL) -> AVURLAsset { DYMedia.asset(url) }

    public static func logLaunch(_ step: String) {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return }
        let t = info.kp_proc.p_starttime, start = Double(t.tv_sec) + Double(t.tv_usec) / 1e6
        DYLiveModel.log("DDLAUNCH \(step) \(Int((Date.now.timeIntervalSince1970 - start) * 1000))ms")
    }

    /// 这台设备上的抖音登录，存成文件。等于账号本身，只能由用户自己导出
    public func exportLogin() async throws -> URL { try await SessionKeeper.shared.export() }

    /// 用导出的文件登录
    public func importLogin(_ data: Data) async throws {
        try await SessionKeeper.shared.use(data)
        await sessionChanged()
        guard me == nil else { return }
        // 资料没读出来：抖音明说没登录才算失效，网络不好的先留着
        do { me = Profile(try await bridge.selfProfile()) } catch {
            guard case .needsLogin = AweError.from(error) else { return }
            try await signOut(localOnly: true)
            throw AweError.failed("凭据已失效")
        }
    }

    /// 先让抖音作废这次登录，确认了再清本机。没确认就抛错，本机的不动。localOnly 是只清本机
    public func signOut(localOnly: Bool = false) async throws {
        SessionKeeper.shared.isOurs = true
        // cookie 变化的通知晚一点才到
        defer { Task { try? await Task.sleep(for: .seconds(2)); SessionKeeper.shared.isOurs = false } }
        if !localOnly { try await DYLogout.revoke() }
        SessionKeeper.shared.forget()
        DYCookieJar.dropNativeSession(reason: "sign-out")
        let store = WKWebsiteDataStore.default()
        func ours(_ domain: String) -> Bool {
            let d = domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return ["douyin.com", "iesdouyin.com", "amemv.com", "snssdk.com"].contains { d == $0 || d.hasSuffix("." + $0) }
        }
        for c in await store.httpCookieStore.allCookies() where ours(c.domain) { await store.httpCookieStore.deleteCookie(c) }
        let types: Set<String> = [WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases]
        await store.removeData(ofTypes: types, for: await store.dataRecords(ofTypes: types).filter { ours($0.displayName) })
        DYGuest.reset()
        await sessionChanged()
    }

    // MARK: 信息流

    /// 推荐：统一走网页签名版首页「推荐」竖屏流（/aweme/v1/web/tab/feed/），与主线一致；
    /// 竖横比例由设置的「竖屏视频比例」三档控制，不再走匿名 App 接口。广告直接去掉；直播间按「推荐里插入直播间」开关保留或去掉；
    /// 设了「推荐视频时效」时按发布时间多拉几批凑够，全过期就退回最新的一批避免断粮
    public func recommended() async throws -> [Post] {
        try await wrap {
            let liveOn = AweFeedLive.isEnabled
            var out: [Post] = []
            var seen = Set<String>()
            var bestBatch: [Post] = []
            var bestNewest = Date.distantPast
            let maxBatches = AweFeedFreshness.maxAge == nil ? 3 : 8
            for _ in 0..<maxBatches {
                let items = try await self.bridge.fetchFeed().items.filter { $0.isAd != true && (liveOn || $0.live == nil) }
                if items.isEmpty { continue }
                let posts = items.map(Post.init)
                let newest = posts.compactMap(\.published).max() ?? .distantPast
                if newest >= bestNewest {
                    bestNewest = newest
                    bestBatch = posts
                }
                for p in posts where AweFeedFreshness.isFresh(p) && seen.insert(p.id).inserted { out.append(p) }
                if out.count >= 10 { break }
            }
            if !out.isEmpty { return out }
            return bestBatch.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
        }
    }

    public func following(_ cursor: String?) async throws -> Page<Post> {
        try await wrap { Self.page(try await self.bridge.followFeed(cursor: cursor ?? "0")) }
    }

    public func post(_ id: String) async throws -> Post { try await wrap { Post(try await self.bridge.awemeDetail(id)) } }

    /// 起播时报一次，推荐才会跟着看过的内容走。每条只报一次
    public func reportWatching(_ post: Post, previousSeen: Bool) {
        guard post.live == nil, lastReported != post.id else { return }
        let previous = lastReported
        lastReported = post.id
        // 上报要走签名网页；没登录就不为它把网页开起来
        guard session == .signedIn else { return }
        Task { await bridge.reportWatch(post.raw, preID: previous, preSeen: previousSeen) }
    }

    // MARK: 互动

    public func setLiked(_ post: Post, _ on: Bool) async throws {
        #if DEBUG
        if DebugInbox.isOn { return }
        #endif
        try await act("赞") { try await self.bridge.digg(post.id, like: on, itemType: post.raw.diggItemType) }
    }

    public func setCollected(_ post: Post, _ on: Bool) async throws {
        try await act("收藏") { try await self.bridge.favorite(post.id, add: on) }
    }

    public func notInterested(_ post: Post) async throws { try await act("不感兴趣") { try await self.bridge.dislike(post.id) } }

    public func setFollowed(_ author: Author, _ on: Bool) async throws {
        try requireLogin()
        try await wrap {
            if on {
                if let why = try await self.bridge.followVideoAuthor(author.raw) { throw AweError.failed(why) }
            } else {
                var uid = author.uid
                if uid == nil, let sec = author.secUid { uid = try await self.bridge.followState(sec: sec).uid }
                guard let uid else { throw AweError.failed("作者信息加载失败") }
                try Self.check(try await self.bridge.followUser(uid, follow: false))
                self.bridge.rememberFollow(author.raw, followed: false)
            }
        }
    }

    // MARK: 评论

    public func comments(_ post: Post, _ cursor: String?) async throws -> (page: Page<Comment>, total: Int) {
        try await wrap {
            let r = try await self.bridge.fetchComments(post.id, cursor: Int(cursor ?? "0") ?? 0)
            return (Page(r.items.map(Comment.init), String(r.cursor), r.hasMore), r.total)
        }
    }

    public func replies(_ post: Post, to comment: Comment, _ cursor: String?) async throws -> Page<Comment> {
        try await wrap {
            let r = try await self.bridge.fetchReplies(post.id, commentID: comment.id, cursor: Int(cursor ?? "0") ?? 0)
            return Page(r.items.map(Comment.init), String(r.cursor), r.hasMore)
        }
    }

    /// thread：一级评论；target：楼中楼里被回复的那一条（直接回一级评论时为空）
    /// image：相册里的原始文件，一条评论最多一张
    public func send(_ text: String, image: Data? = nil, on post: Post, thread: Comment? = nil, target: Comment? = nil) async throws -> Comment {
        try requireLogin()
        return try await wrap {
            var uploaded: DYImageXUploadResult?
            if let image {
                guard let ready = await Task.detached(operation: { DYCommentImagePrep.prepare(image) }).value else { throw AweError.failed("图片无法读取") }
                uploaded = try await self.bridge.uploadCommentImage(ready.data, fileName: ready.fileName, measured: ready.measured)
            }
            return Comment(try await self.bridge.publishComment(post.id, text: text, replyID: thread?.id, replyToReplyID: target?.id, image: uploaded))
        }
    }

    public func setLiked(_ comment: Comment, on post: Post, _ liked: Bool) async throws {
        try await act("评论赞") { try await self.bridge.diggComment(comment.id, awemeID: post.id, like: liked) }
    }

    /// 评论里能 @ 的人：互相关注和最近互动过的
    public func friends() async -> [Author] {
        #if DEBUG
        if DebugInbox.isOn { return Inbox.shared.conversations.compactMap(\.peer) }
        #endif
        guard session == .signedIn, let r = try? await bridge.followingUsers() else { return [] }
        return r.items.map { Author(.init(name: $0.name, avatar: $0.avatar, secUid: $0.secUid, uid: nil)) }
    }

    public func delete(_ comment: Comment) async throws { try await act("删评论") { try await self.bridge.deleteComment(comment.id) } }

    public func isMine(_ comment: Comment) -> Bool { me != nil && comment.author.secUid != nil && comment.author.secUid == me?.author.secUid }
    public func isMe(_ author: Author) -> Bool { me != nil && author.secUid != nil && author.secUid == me?.author.secUid }

    func sendDanmaku(_ text: String, on post: Post, at time: Double) async throws -> String {
        try requireLogin()
        return try await wrap { try await self.bridge.postDanmaku(post.id, text: text, offset: time) }
    }

    /// 用户点进输入框：开始计时，并提前把签名页备好
    public func composeBegan() {
        DYCommentTiming.composeBegan()
        if session == .signedIn { Task { await bridge.prepareSigning() } }
    }

    // MARK: 主页和列表

    public func profile(_ author: Author) async throws -> Profile {
        guard let sec = author.secUid else { throw AweError.failed("作者信息加载失败") }
        return try await wrap { Profile(try await self.bridge.userProfile(sec)) }
    }

    public func isFollowing(_ author: Author) async -> Bool {
        guard let sec = author.secUid, let s = try? await bridge.followState(sec: sec) else { return author.isFollowed }
        return s.followed
    }

    public func posts(of author: Author, _ cursor: String?) async throws -> Page<Post> {
        guard let sec = author.secUid else { throw AweError.failed("作者信息加载失败") }
        return try await wrap { Self.page(try await self.bridge.userPosts(sec, cursor: cursor ?? "0")) }
    }

    public func library(_ kind: Library, _ cursor: String?) async throws -> Page<Post> {
        try await wrap { Self.page(try await self.bridge.myList(kind.kind, cursor: cursor ?? "0")) }
    }

    // MARK: 搜索

    public func hotTopics(_ board: HotBoard = .hot) async -> [HotTopic] {
        await bridge.hotSearch(type: board.query.type, sub: board.query.sub).map {
            HotTopic(title: $0.word, rank: $0.pos, heat: $0.hot, label: $0.label.flatMap(URL.init(string:)), sentence: $0.sentence)
        }
    }

    /// 热榜某一条的视频，不登录也能看
    public func posts(on topic: HotTopic, _ cursor: String?) async throws -> Page<Post> {
        try await wrap { Self.page(try await self.bridge.hotVideos(topic.title, sentence: topic.sentence, offset: cursor ?? "0")) }
    }

    /// 同城：某个城市的作品，一直往下都有新的。不用登录，也不带账号
    public func nearby(_ city: City) async throws -> [Post] { try await wrap { try await NearbyFeed.posts(city: city.code).map(Post.init) } }

    /// 猜你想看：图文笔记，一直往下都有新的。不用登录，也不带账号
    public func notes(_ cursor: String?) async throws -> Page<Post> {
        try await wrap { Page(try await FallFeed.notes().map(Post.init), "more", true) }
    }

    public func guesses() async -> [Guess] { await bridge.guesses().map { Guess(word: $0.word, isHot: $0.hot) } }

    public func suggestions(_ text: String) async -> [String] { await bridge.suggest(text).map(\.word) }

    public func searchPosts(_ text: String, _ cursor: String?) async throws -> Page<Post> {
        try await wrap { Self.page(try await self.bridge.search(text, offset: cursor ?? "0")) }
    }

    public func searchUsers(_ text: String, _ cursor: String?) async throws -> Page<Author> {
        try await wrap {
            let r = try await self.bridge.searchUsers(text, offset: cursor ?? "0")
            return Page(r.items.map { Author($0.author) }, r.cursor, r.hasMore)
        }
    }

    // MARK: 直播

    public func liveRooms(reset: Bool) async throws -> [LiveRoom] {
        try await wrap {
            await DYGuest.ensure()
            return try await self.bridge.fetchLive(reset: reset).filter { !$0.isAudioOnly }.map(LiveRoom.init)
        }
    }

    /// 直播排成一条流来刷：每页是一个直播间的画面，点进去才是直播间
    public func livePosts(reset: Bool) async throws -> [Post] {
        try await wrap {
            await DYGuest.ensure()
            return try await self.bridge.fetchLive(reset: reset).filter { !$0.isAudioOnly && !$0.liveStreams.isEmpty }.map { r in
                Post(DYAweme(id: "live_\(r.id)", desc: r.title, width: r.portrait ? 1080 : 1920, height: r.portrait ? 1920 : 1080, duration: 0, play: nil, cover: r.cover, images: [],
                             author: .init(name: r.owner, avatar: r.avatar, secUid: r.ownerSec, uid: r.ownerUID, follow: r.ownerFollow),
                             stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "", isCollect: nil, awemeType: 101,
                             live: .init(roomID: r.id, webRid: r.webRid, title: r.title, owner: r.owner, avatar: r.avatar, cover: r.cover, viewers: r.viewers,
                                         hls: r.hls, flv: r.flv ?? [:], portrait: r.portrait, def: r.def, ownerSec: r.ownerSec, ownerUID: r.ownerUID, ownerFollow: r.ownerFollow)))
            }
        }
    }

    public func followedLiveRooms() async -> [LiveRoom] {
        guard session == .signedIn else { return [] }
        return ((try? await bridge.fetchFollowLive()) ?? []).map(LiveRoom.init)
    }

    /// 关注列表里的房间只有封面没有播放地址，点开时再取
    public func resolve(_ room: LiveRoom) async throws -> LiveRoom {
        guard room.streams.isEmpty else { return room }
        let r = await bridge.resolveFollowRoom(webRid: room.webRid)
        guard let first = r.items.first else { throw AweError.failed("直播已结束") }
        return LiveRoom(first)
    }

    // MARK: 消息

    public func notices(_ group: Notice.Group, _ cursor: String?) async throws -> Page<Notice> {
        try requireLogin()
        return try await wrap {
            let r = try await self.bridge.notices(group: group.number, maxTime: Int(cursor ?? "0") ?? 0, markRead: cursor == nil)
            return Page(r.items.map(Notice.init), String(r.maxTime), r.hasMore)
        }
    }

    /// 抖音那边报多少就是多少。没拿到是 nil，别当成 0 把角标清了
    public func unreadNotices() async -> Int? {
        guard session == .signedIn else { return 0 }
        guard let counts = try? await bridge.noticeCounts() else { return nil }
        return counts.first { $0.group == Notice.Group.all.number }?.count ?? 0
    }

    // MARK: 下载

    /// 下到临时目录，给「保存到相册」用。图集返回多张图，视频返回一个文件
    public func download(_ post: Post) async throws -> (files: [URL], isVideo: Bool) {
        let sources = post.isGallery ? post.images : [post.raw.play.flatMap(URL.init(string:))].compactMap { $0 }
        guard !sources.isEmpty else { throw AweError.failed("该作品无法保存") }
        if !post.isGallery, let local = DYVideoCache.localURL(post.id) { return ([local], true) }
        var files: [URL] = []
        for (i, url) in sources.enumerated() {
            var r = URLRequest(url: url)
            DYMedia.headers.forEach { r.setValue($1, forHTTPHeaderField: $0) }
            let (tmp, resp) = try await URLSession.shared.download(for: r)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw AweError.failed("下载失败，请稍后重试") }
            let to = FileManager.default.temporaryDirectory.appendingPathComponent("\(post.id)_\(i)." + (post.isGallery ? "img" : "mp4"))
            try? FileManager.default.removeItem(at: to)
            try FileManager.default.moveItem(at: tmp, to: to)
            files.append(to)
        }
        return (files, !post.isGallery)
    }

    // MARK: 缓存

    public nonisolated static func cacheBytes() -> Int { DYVideoCache.usedBytes() + DYStreamStore.shared.usedBytes() }
    public nonisolated static func clearCache() {
        DYVideoCache.clear()
        DYStreamStore.shared.clearAll()
    }

    // MARK: 私有

    private static func page(_ r: (items: [DYAweme], cursor: String, hasMore: Bool)) -> Page<Post> {
        Page(r.items.map(Post.init), r.cursor, r.hasMore)
    }

    private func requireLogin() throws { if session != .signedIn { throw AweError.needsLogin } }

    private func act(_ name: String, _ body: () async throws -> DYActionResult) async throws {
        try requireLogin()
        do {
            try await wrap { try Self.check(try await body()) }
            DYLiveModel.log("DDACT \(name) 成功")
        } catch {
            DYLiveModel.log("DDACT \(name) \(error.localizedDescription)")
            throw await verified(error)
        }
    }

    /// 报「未登录」时先问一次自己的资料。资料读得到就是抖音只拦了这一下，不该让人重新登录
    func verified(_ error: Error) async -> Error {
        guard case AweError.needsLogin = error, session == .signedIn else { return error }
        do {
            _ = try await bridge.selfProfile()
            DYLiveModel.log("DDSESSION 报未登录，但资料读得到，登录还在")
            return AweError.failed("操作失败，请稍后再试")
        } catch {
            guard case AweError.needsLogin = AweError.from(error) else { return AweError.failed("网络不稳定，请重试") }
            DYLiveModel.log("DDSESSION 抖音已经不认这次登录")
            return AweError.needsLogin
        }
    }

    private static func check(_ r: DYActionResult) throws {
        switch r {
        case .ok: return
        case .notLoggedIn: throw AweError.needsLogin
        case .failed(let m): throw AweError.failed(m)
        }
    }

    private func wrap<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() }
        catch is CancellationError { throw CancellationError() }
        catch { throw AweError.from(error) }
    }
}
