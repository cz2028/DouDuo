// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import AweCore
import SwiftUI

/// 上下滑能翻到的那些直播间，从哪面墙进来就是哪面墙的顺序
@MainActor
enum LiveLineup { static var rooms: [LiveRoom] = [] }

/// 直播间，上下滑换下一间
struct LiveRoomScreen: View {
    @Environment(AweClient.self) private var client
    @State private var rooms: [LiveRoom]
    @State private var current: String
    @State private var position: ScrollPosition
    /// 手指翻的才算换房间。折叠、转屏时位置也会变，那不算
    @State private var isTurning = false
    @State private var writes = false
    @State private var isLoading = false

    init(room: LiveRoom) {
        let all = LiveLineup.rooms
        _rooms = State(initialValue: all.contains { $0.id == room.id } ? all : [room])
        _current = State(initialValue: room.id)
        _position = State(initialValue: ScrollPosition(id: room.id))
    }

    var body: some View {
        GeometryReader { geo in
            let safe = keyboard(geo.safeAreaInsets)
            let box = CGSize(width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing, height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rooms) { r in
                        LivePage(room: r, isCurrent: r.id == current, box: box, safe: safe, fold: geo.fold, writes: $writes)
                            .frame(width: box.width, height: box.height)
                            .clipped()
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition($position)
            .onScrollPhaseChange { _, phase in
                isTurning = phase != .idle
                if phase == .idle { Task { await more() } }
                if phase == .idle, position.viewID(type: String.self) != current { position.scrollTo(id: current) }
            }
            .onChange(of: position.viewID(type: String.self)) { _, id in if isTurning, let id { current = id } }
            .onChange(of: box) { position.scrollTo(id: current) }
            .scrollIndicators(.hidden)
            .scrollDisabled(writes)
            .ignoresSafeArea()
        }
        .background(Color(AmbientView.base))
        .immersive()
        // 抖音直播间不显示时间和电量，顶上整行留给主播和观众
        .toolbarVisibility(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden()
        .statusBarHidden()
        .task(id: current) { await more() }
    }

    private func keyboard(_ e: EdgeInsets) -> EdgeInsets {
        #if DEBUG
        // 模拟器接着硬键盘时不弹软键盘，用它核对排版
        if writes, let h = ProcessInfo.processInfo.environment["AWE_KEYBOARD"].flatMap(Double.init) { var e = e; e.bottom = h; return e }
        #endif
        return e
    }

    /// 快翻到底了接着拉
    private func more() async {
        guard !isLoading, let i = rooms.firstIndex(where: { $0.id == current }), i >= rooms.count - 3 else { return }
        isLoading = true
        defer { isLoading = false }
        guard let next = try? await client.liveRooms(reset: false) else { return }
        let have = Set(rooms.map(\.id))
        rooms += next.filter { !have.contains($0.id) }
    }
}

/// 一间：左上主播，右上观众，左下聊天，底部输入。点一下画面全部隐藏
private struct LivePage: View {
    let room: LiveRoom
    let isCurrent: Bool
    let box: CGSize
    let safe: EdgeInsets
    let fold: Fold?
    @Binding var writes: Bool

    @Environment(AweClient.self) private var client
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var phase
    @AppStorage("live.flying") private var flies = false
    @State private var player = LivePlayer()
    @State private var chat = LiveChat()
    @State private var isClear = false
    @State private var isFollowed: Bool?
    @State private var hearts = Hearts()
    @State private var lastLike = Date.distantPast
    @State private var heartButton = CGRect.zero

    /// 画面和各块内容放哪儿
    private struct Plan {
        var media: CGRect
        /// 顶上那行
        var top: CGRect
        /// 聊天和输入
        var talk: CGRect
        /// 操作按钮单独放右下角，不跟输入框挤一行
        var splitsActions = false
        /// 右边能用到哪儿
        var edge: CGFloat = 0
    }

    private var plan: Plan {
        let aspect = player.size.map { $0.width / max($0.height, 1) } ?? (room.isPortrait ? 9.0 / 16 : 16.0 / 9)
        let stage = fold?.first ?? CGRect(origin: .zero, size: box)
        let size = FeedCell.mediaSize(aspect: aspect, in: stage.size)
        var media = CGRect(x: stage.midX - size.width / 2, y: stage.midY - size.height / 2, width: size.width, height: size.height)
        // 状态栏收起来以后，内屏四边都能用；外屏右上角有摄像头孔，只有顶上那行要让。横着拿的普通 iPhone 两边照让
        let isRoomy = min(box.width, box.height) > 600, isUpright = box.height > box.width
        let left = isRoomy ? 12 : max(safe.leading, 12), top = isRoomy ? 14 : max(safe.top, 14)
        let right = isRoomy || isUpright ? 12 : max(safe.trailing, 12)
        let foot = safe.bottom > 60 ? safe.bottom + 8 : max(safe.bottom - 22, 8)
        let bar = CGRect(x: left, y: top, width: box.width - left - (isRoomy ? 12 : max(safe.trailing, 12)), height: 44)
        // 键盘出来后从底往上至少留这么高，不够就往画面上叠
        func talk(x: CGFloat, y: CGFloat, width: CGFloat) -> CGRect {
            let y = max(min(y, box.height - foot - 190), top + 52)
            return CGRect(x: x, y: y, width: width, height: max(box.height - y - foot, 54))
        }
        if let fold {
            // 立着：上半屏画面，下半屏聊天。当书拿：左边画面，右边全是文字
            let pane = fold.second
            if fold.isTabletop {
                return Plan(media: media, top: bar, talk: talk(x: left, y: pane.minY + 12, width: box.width - left - right))
            }
            let x = pane.minX + 12, w = pane.width - 12 - right
            return Plan(media: media, top: CGRect(x: x, y: top, width: w, height: 44), talk: talk(x: x, y: top + 56, width: w))
        }
        let gutter = media.minX
        if gutter > 240 {
            // 横过来看竖屏直播：聊天放画面左边的空地，不挡人
            let y = max(box.height * 0.36, bar.maxY + 12)
            return Plan(media: media, top: bar, talk: talk(x: left, y: y, width: gutter - left - 12), splitsActions: true, edge: box.width - right)
        }
        if size.height < box.height * 0.6 {
            // 竖着看横屏直播：画面在上，底下整块是聊天
            media.origin.y = bar.maxY + 12
            let y = media.maxY + 8
            return Plan(media: media, top: bar, talk: talk(x: left, y: y, width: box.width - left - right))
        }
        let isWide = box.width > box.height
        let y = max(box.height * (isWide ? 0.5 : 0.58), bar.maxY + 12)
        return Plan(media: media, top: bar, talk: talk(x: left, y: y, width: isWide ? 320 : box.width - left - right), splitsActions: isWide, edge: box.width - right)
    }

    var body: some View {
        let p = plan
        ZStack(alignment: .topLeading) {
            ZStack {
                Ambient(url: room.cover)
                picture.frame(width: p.media.width, height: p.media.height).clipped().position(x: p.media.midX, y: p.media.midY)
            }
            .contentShape(.rect)
            // 只装在画面这一层：装在外面会把上面按钮的点击也抢走
            .gesture(taps)
            .gesture(PokeGesture(space: .named("live")) { like(at: $0) })
            HeartLayer(hearts: hearts)
            if !isClear {
                Group {
                    header.frame(width: p.top.width, height: p.top.height).offset(x: p.top.minX, y: p.top.minY)
                    talk(p).frame(width: p.talk.width, height: p.talk.height, alignment: .bottomLeading).offset(x: p.talk.minX, y: p.talk.minY)
                    if p.splitsActions {
                        actions.frame(width: p.edge, height: p.talk.maxY, alignment: .bottomTrailing).allowsHitTesting(!writes).opacity(writes ? 0 : 1)
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(width: box.width, height: box.height, alignment: .topLeading)
        .coordinateSpace(.named("live"))
        .animation(.smooth(duration: 0.3), value: player.size)
        // 连着翻过去的不连，停下来再开
        .task(id: isCurrent) {
            guard isCurrent else { player.close(); chat.close(); return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await connect()
        }
        .task(id: "\(isCurrent)|\(client.session)") {
            guard isCurrent, client.session == .signedIn else { return }
            isFollowed = await client.isFollowing(room.owner)
        }
        .onDisappear { player.close(); chat.close() }
        .onChange(of: client.generation) { if isCurrent { chat.reload() } }
        // 打开多任务切换器时先停住，回来接着放最新的画面；退到后台就断开，回来重新连
        .onChange(of: phase) { old, new in
            guard isCurrent else { return }
            switch new {
            case .active where hasLeft: hasLeft = false; Task { await connect() }
            case .active: player.setSuspended(false)
            case .background: hasLeft = true; player.close(); chat.close()
            default: player.setSuspended(true)
            }
        }
    }

    @State private var hasLeft = false

    /// 单击清屏。双击和狂戳是点赞，由 PokeGesture 管，这里只是等一等别抢
    private var taps: some Gesture {
        TapGesture(count: 2).exclusively(before: TapGesture().onEnded {
            guard Date.now.timeIntervalSince(lastLike) > 0.8 else { return }
            withAnimation(.smooth(duration: 0.25)) { if writes { writes = false } else { isClear.toggle() } }
        })
    }

    private func connect() async {
        chat.open(room)
        await player.open(room)
    }

    // MARK: 画面

    private var picture: some View {
        ZStack {
            if player.size == nil { RemoteImage(url: room.cover, pixels: 1280).opacity(0.5) }
            LiveCanvas(layer: player.layer)
            if chat.hasEnded {
                ContentUnavailableView("直播已结束", systemImage: "play.slash")
            } else if let e = player.error {
                ContentUnavailableView { Label("无法播放", systemImage: "play.slash") } description: { Text(e) } actions: {
                    Button("重试") { Task { await player.open(room) } }.buttonStyle(.glass)
                }
            } else if player.isWaiting { ProgressView().controlSize(.large) }
            if flies, !isClear { FlyingChat(chat: chat, topInset: 64, right: 0) }
        }
    }

    // MARK: 顶上：主播和观众

    /// 放不下时先减观众头像，主播名字尽量写全
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            header(faces: 3)
            header(faces: 1)
            header(faces: 0)
        }
    }

    private func header(faces: Int) -> some View {
        HStack(spacing: 8) {
            host
            Spacer(minLength: 0)
            audience(faces)
            Button("关闭", systemImage: "xmark") { router.back() }
                .labelStyle(.iconOnly).font(.system(size: 15, weight: .semibold)).buttonStyle(.plain)
                .frame(width: 44, height: 44).contentShape(.circle)
                .glassEffect(.regular, in: .circle)
        }
        .foregroundStyle(.white)
        .holdsTaps()
    }

    private var host: some View {
        HStack(spacing: 8) {
            Button { router.open(.author(room.owner)) } label: {
                HStack(spacing: 8) {
                    Avatar(url: room.owner.avatar, size: 36)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(room.owner.name).font(.footnote.weight(.semibold))
                        if let n = chat.likes {
                            Text("\(n.short)本场点赞").font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                                .contentTransition(.numericText()).animation(.smooth, value: n)
                        }
                    }
                    .lineLimit(1)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(room.owner.name)的主页")
            if isFollowed != true, !client.isMe(room.owner) {
                Button("关注", action: follow)
                    .font(.footnote.weight(.semibold)).buttonStyle(.plain)
                    .padding(.horizontal, 13).frame(height: 32).background(.brand, in: .capsule)
                    .contentShape(.capsule)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .padding(.leading, 4).padding(.trailing, isFollowed == true ? 16 : 6)
        .frame(height: 44)
        .glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder private func audience(_ faces: Int) -> some View {
        let viewers = chat.viewers.prefix(faces)
        let count = chat.online.map(\.short) ?? room.viewers
        if !count.isEmpty {
            HStack(spacing: 7) {
                if !viewers.isEmpty {
                    HStack(spacing: -9) {
                        ForEach(Array(viewers.enumerated()), id: \.element) { i, u in Avatar(url: u, size: 28).zIndex(Double(-i)) }
                    }
                    .transition(.opacity)
                }
                Text(count).font(.footnote.weight(.semibold)).monospacedDigit().lineLimit(1).contentTransition(.numericText())
            }
            .padding(.leading, viewers.isEmpty ? 14 : 8).padding(.trailing, 14)
            .frame(height: 44)
            .glassEffect(.regular, in: .capsule)
            .fixedSize()
            .animation(.smooth(duration: 0.3), value: chat.viewers)
            .animation(.smooth(duration: 0.3), value: count)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(count)人在线")
        }
    }

    // MARK: 底下：聊天、输入、操作

    private func talk(_ p: Plan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !flies {
                LiveChatList(chat: chat).gesture(taps).frame(minWidth: 0, maxWidth: 420, minHeight: writes ? 130 : 0, maxHeight: .infinity, alignment: .bottomLeading)
                    // 竖屏时右边留一条，不把人全盖住
                    .padding(.trailing, p.talk.width > 330 && fold == nil && p.media.maxY > p.talk.minY ? p.talk.width * 0.18 : 0)
            }
            Group { if writes, isCurrent {
                DanmakuBar(placeholder: "说点什么") { try await chat.send($0) } close: { withAnimation(.smooth(duration: 0.3)) { writes = false } }
                    .transition(.blurReplace)
            } else {
                HStack(spacing: 8) {
                    Button(action: write) {
                        HStack {
                            Text("说点什么").foregroundStyle(.white.opacity(0.7))
                            Spacer(minLength: 0)
                            Image(systemName: "face.smiling").font(.system(size: 19)).foregroundStyle(.white.opacity(0.7))
                        }
                        .font(.subheadline)
                        .padding(.leading, 16).padding(.trailing, 13)
                        .frame(maxWidth: .infinity).frame(height: 44).contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .capsule)
                    if !p.splitsActions { actions }
                }
                .transition(.blurReplace)
            } }
            .avoidsCamera()
            .holdsTaps()
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("点赞", systemImage: "heart.fill") { like(at: CGPoint(x: heartButton.midX, y: heartButton.minY - 50)) }
                .foregroundStyle(.brand)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("live")) } action: { heartButton = $0 }
                .modifier(Round())
            ShareLink(item: room.webURL, subject: Text(room.owner.name), message: Text(room.title)) { Label("分享", systemImage: "arrowshape.turn.up.right.fill") }
                .modifier(Round())
            Menu("更多", systemImage: "ellipsis") {
                Button("清屏", systemImage: "rectangle") { withAnimation(.smooth(duration: 0.25)) { isClear = true } }
                Toggle("飞行弹幕", systemImage: "text.line.first.and.arrowtriangle.forward", isOn: $flies)
                Button("重新连接", systemImage: "arrow.clockwise") { player.close(); Task { await player.open(room) } }
            }
            .modifier(Round())
        }
        .holdsTaps()
    }

    private struct Round: ViewModifier {
        func body(content: Content) -> some View {
            content.labelStyle(.iconOnly).font(.system(size: 18, weight: .medium)).buttonStyle(.plain).menuStyle(.button)
                .frame(width: 44, height: 44).contentShape(.circle)
                .glassEffect(.regular, in: .circle)
        }
    }

    // MARK: 动作

    private func write() {
        guard client.session == .signedIn else { router.showsLogin = true; return }
        if case .unavailable(let why) = chat.speaking { router.say(why); return }
        withAnimation(.smooth(duration: 0.3)) { writes = true }
    }

    private func follow() {
        guard client.session == .signedIn else { router.showsLogin = true; return }
        withAnimation(.snappy) { isFollowed = true }
        Task { do { try await client.setFollowed(room.owner, true) } catch { withAnimation { isFollowed = false }; router.handle(error) } }
    }

    private func like(at point: CGPoint) {
        do {
            try chat.like()
            lastLike = .now
            hearts.pop(at: point)
            Hearts.buzz()
        } catch { router.handle(error) }
    }
}

private extension View {
    /// 按钮点偏一点，或者连点时按钮正忙，这一下会漏到画面上变成清屏，按钮就全没了。垫一层接住
    func holdsTaps() -> some View {
        background { Color.clear.contentShape(.rect).onTapGesture {}.padding(EdgeInsets(top: -8, leading: -12, bottom: -24, trailing: -12)) }
    }
}

private struct LiveCanvas: UIViewRepresentable {
    let layer: CALayer
    func makeUIView(context: Context) -> Host { let v = Host(); v.hosted = layer; (layer as? AVSampleBufferDisplayLayer)?.videoGravity = .resizeAspectFill; v.layer.addSublayer(layer); v.isUserInteractionEnabled = false; return v }
    func updateUIView(_ v: Host, context: Context) {}

    final class Host: UIView {
        var hosted: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }
    }
}
