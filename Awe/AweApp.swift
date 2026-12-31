// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import SwiftUI

@main
struct AweApp: App {
    @UIApplicationDelegateAdaptor(AweAppDelegate.self) private var appDelegate
    @State private var client = AweClient.shared
    @State private var router = Router()

    init() {
        AweClient.logLaunch("init")
        AweMute.apply()
        Task { @MainActor in AweClient.warmUpGuest() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(client)
                .environment(router)
                #if DEBUG
                .modifier(DebugFrame())
                #endif
        }
    }
}

#if DEBUG
/// 没有对应机型的模拟器时，用 AWE_FRAME=393x852 在展开的 Duo 上框出那个尺寸，当直板机看。转屏时跟着横过来
struct DebugFrame: ViewModifier {
    static let size: CGSize? = {
        let p = (ProcessInfo.processInfo.environment["AWE_FRAME"] ?? "").split(separator: "x").compactMap { Double($0) }
        return p.count == 2 ? CGSize(width: p[0], height: p[1]) : nil
    }()

    func body(content: Content) -> some View {
        if let s = Self.size {
            GeometryReader { geo in
                let isWide = geo.size.width > geo.size.height
                content.safeAreaPadding(isWide ? .init(top: 0, leading: 59, bottom: 21, trailing: 59) : .init(top: 59, leading: 0, bottom: 34, trailing: 0))
                    .frame(width: isWide ? s.height : s.width, height: isWide ? s.width : s.height).clipped()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        } else { content }
    }
}
#endif

enum Route: Hashable {
    /// 四条主要的流，放哪条看 Router.stream
    case feed
    /// 全屏看一条流。命名空间是它从哪面墙上放大出来的
    case watch(FeedModel, Namespace.ID)
    /// 直播间，后两个是它从哪儿放大出来的
    case live(LiveRoom, String, Namespace.ID)
    case post(String)
    case listen(Listener)
    case author(Author)
    case chat(Conversation)
    case update(Updater.Release)
    case search, me, messages, notices, strangers, settings
}

/// 整个 app 只有一个导航栈：底下是作品墙，启动时直接停在视频上
@MainActor
@Observable
final class Router {
    let recommended = FeedModel.recommended(.shared)
    let following = FeedModel.following(.shared)
    let nearby = FeedModel.nearby(.shared)
    let live = FeedModel.live(.shared)
    var stream = StreamOrder.shared.first
    /// 搜索页的词和笔记，进进出出都留着，要换由用户点
    var guesses: [Guess] = []
    let notes = Paged<Post>(PostStore.notes.load()) { try await AweClient.shared.notes($0) }
    @ObservationIgnored private var hasStocked = false
    /// 给下次打开备一批新的，到时候直接就有，又不和这次重样
    func stockNotes() async {
        guard !hasStocked else { return }
        hasStocked = true
        if let p = try? await AweClient.shared.notes("more") { PostStore.notes.save(p.items) }
    }
    func model(_ s: Stream) -> FeedModel {
        switch s {
        case .recommended: recommended
        case .following: following
        case .nearby: nearby
        case .live: live
        }
    }
    var path: [Route] { didSet { if oldValue.first == .feed, path.isEmpty { left = stream } } }
    /// 从哪条流回到首页的，首页底下那颗胶囊回得去
    private(set) var left: Stream?
    /// 这次是从胶囊放大出来的，不是从卡片
    private(set) var fromPill = false
    func resume() {
        guard let left else { return }
        stream = left
        fromPill = true
        open(.feed)
        Task { try? await Task.sleep(for: .seconds(1)); fromPill = false }
    }
    var showsLogin = false
    /// 现在屏幕上从下到上的几层，登录从最上面那层弹出来
    @ObservationIgnored var loginHosts: [UUID] = []
    /// 评论、赞这些互动消息的未读数
    var unread = 0
    func countNotices() async { if let n = await AweClient.shared.unreadNotices() { unread = n } }
    /// 消息按钮上的角标，设置里可以关掉
    var allUnread: Int { hidesBadge ? 0 : unread + Inbox.shared.unread }
    var hidesBadge = UserDefaults.standard.bool(forKey: "badge.hidden") { didSet { UserDefaults.standard.set(hidesBadge, forKey: "badge.hidden") } }
    private(set) var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    init() { path = [.feed] }

    func open(_ r: Route) { if path.last != r { path.append(r) } }
    /// 看视频和直播时，盖上来的东西也用深色
    var isImmersive: Bool {
        switch path.last { case .feed, .watch, .live, .post, .listen: true; default: false }
    }
    /// 把一条流当歌单听。没给名字的是首页那几条流
    func listen(_ model: FeedModel) { listen(.list(model, model.name)) }
    func listen(_ s: Stream) { listen(.stream(s)) }
    private func listen(_ source: Listener.Source) {
        let l = Listener(source, router: self)
        // 先接过来再盖上去，声音不断
        l.setFront(true)
        open(.listen(l))
    }
    func back() { if !path.isEmpty { path.removeLast() } }

    func say(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            if !Task.isCancelled { notice = nil }
        }
    }

    /// 出错时统一走这里：没登录就弹登录，其余给一句话
    func handle(_ error: Error) {
        if error is CancellationError { return }
        if case AweError.needsLogin = error { showsLogin = true } else { say(error.localizedDescription) }
    }
}

struct RootView: View {
    @Environment(AweClient.self) private var client
    @Environment(Router.self) private var router
    @Namespace private var wall
    @AppStorage(Appearance.key) private var appearance = 0

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router.path) {
            WallScreen(zoom: wall)
                .page()
                .navigationDestination(for: Route.self, destination: destination)
        }
        .tint(.ink)
        .hostsLogin()
        .preferredColorScheme(Appearance(rawValue: appearance)?.scheme)
        .overlay(alignment: .top) {
            if let text = router.notice {
                Text(text)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18).padding(.vertical, 11)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.horizontal, 24).padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.smooth(duration: 0.3), value: router.notice)
        .onChange(of: client.generation) {
            router.following.reset()
            Task { await router.recommended.renew() }
        }
        .onAppear { AweClient.logLaunch("root") }
        .task {
            // 先让视频出来
            try? await Task.sleep(for: .seconds(8))
            await Updater.shared.peek()
        }
        .task(id: "\(client.generation)|\(client.session)") {
            // 刚启动先让视频出来，3 秒内不跟首屏抢网
            try? await Task.sleep(for: .seconds(3))
            await router.countNotices()
            Emoticons.shared.loadIfNeeded()
            try? await Task.sleep(for: .seconds(5))
            await Inbox.shared.refresh(minInterval: 60)
        }
    }

    @ViewBuilder private func destination(_ route: Route) -> some View {
        switch route {
        case .feed:
            let model = router.model(router.stream)
            WatchScreen(model: model, isFront: router.path.last == route, isMain: true)
                .navigationTransition(.zoom(sourceID: router.fromPill ? "pill" : model.current?.id ?? "", in: wall))
        case .watch(let model, let from):
            WatchScreen(model: model, isFront: router.path.last == route)
                .navigationTransition(.zoom(sourceID: model.current?.id ?? "", in: from))
        case .live(let room, let id, let from): LiveRoomScreen(room: room).navigationTransition(.zoom(sourceID: id, in: from))
        case .listen(let l): ListenScreen(listener: l, isFront: router.path.last == route)
        case .post(let id): SinglePostScreen(id: id, isFront: router.path.last == route)
        case .author(let a): AuthorScreen(author: a).page()
        case .search: SearchScreen().page()
        case .me: MeScreen().page()
        case .messages: MessagesScreen().page()
        case .notices: NoticesScreen().page()
        case .strangers: StrangersScreen().page()
        case .chat(let c): ChatScreen(c).page()
        case .update(let r): UpdateScreen(release: r).page()
        case .settings: SettingsScreen().page(.grouped)
        }
    }
}
