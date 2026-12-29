// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import SwiftUI

/// 看视频。画面上只有底下一条玻璃，其余都在它里面
struct WatchScreen: View {
    let model: FeedModel
    var isFront = true
    /// 四条主要的流：左右划着换
    var isMain = false

    @Environment(AweClient.self) private var client
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @State private var hearts = Hearts()
    @State private var showsPanel = false
    @State private var sheetHeight: CGFloat = 0
    @State private var isClosing = false
    @State private var scrub: Double?
    /// 正在写弹幕
    @State private var writes = false
    /// 长按播放画面弹出的默认倍速菜单
    @State private var showsRateMenu = false
    /// 文案展开了，和它能点的范围
    @State private var readsAll = false
    @State private var captionHit = CGRect.zero
    /// 工具条点开了；它正放着，按住的时候也算
    @State private var showsTools = false
    @State private var isToolsUp = false
    @State private var press = ToolPress()
    /// 系统把工具栏放在侧边（Duo 外屏、内屏横着）。没有侧栏时按钮放右下角
    @State private var hasStrip = Self.windowHasStrip
    private static var windowHasStrip: Bool {
        let safe = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first?.safeAreaInsets }.first ?? .zero
        return max(safe.left, safe.right) > 40
    }
    /// 清屏：双指一放大就进来，只剩画面。里面再放大就停住
    @State private var isClean = false
    @State private var isZoomed = false
    /// 正横着划，在换流
    @State private var isSwiping = false
    /// 横屏全屏观看：画面铺满、只留弹幕，点一下出一条进度
    @State private var theater = false
    @State private var theaterBar = true
    @State private var theaterHideTask: Task<Void, Never>?
    /// 第一次进来给一次手势提示
    @AppStorage("guide.seen") private var guideSeen = false
    @Namespace private var glass

    /// 当前这条是横屏视频（宽大于高），才给全屏观看
    private var isWideVideo: Bool { model.current.map { $0.live == nil && !$0.isGallery && $0.aspect > 1.05 } == true }
    /// 这台机器适合横屏全屏：直板 iPhone，不是折叠也不是 Duo 外屏
    private var canTheater: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    private static let sideWidth: CGFloat = 372
    private static let panelFraction: CGFloat = 0.62
    /// 底下那一条离屏幕底边多远，让开系统的横杠。键盘出来时跟着上去
    private static func barBottom(_ safe: EdgeInsets) -> CGFloat { safe.bottom > 60 ? safe.bottom + 8 : max(safe.bottom - 12, 12) }

    var body: some View {
        GeometryReader { geo in
            let safe = geo.safeAreaInsets, full = geo.size.height + safe.top + safe.bottom
            // 展开的 Duo 和 iPad 够宽，面板停在视频旁边；窄屏从底下长上来
            let isWide = (geo.size.width >= 744 || (geo.size.width >= 640 && geo.size.width > geo.size.height)) && !theater
            let fold = geo.fold, width = geo.size.width + safe.leading + safe.trailing
            // 只有右边多出来的才是 Duo 的竖排系统栏，画面要让开；直板机横过来两边一样宽，画面照整块屏居中
            let rail = safe.trailing > safe.leading + 1 ? safe.trailing : 0
            // 半折时面板一直在：立着用在下半屏，当书拿在右半边
            let side = fold.map { $0.isTabletop ? 0 : width - $0.first.maxX } ?? 0
            // 宽屏：胶囊原地长成面板，停在左边
            let docks = fold == nil && isWide && showsPanel
            // 视频页顶部的频道栏：竖屏、没系统侧栏（Duo 外屏不显示，展开/直板机才有）、没折、主流、非沉浸状态
            let showsChannels = isMain && fold == nil && rail == 0 && geo.size.height > geo.size.width && !isClean && !showsPanel && !writes && !theater
            let below = fold.map { $0.isTabletop ? full - $0.first.maxY : 0 } ?? (isWide ? 0 : sheetHeight)
            ZStack {
              ZStack {
                // 还没有作品时点空白处也能收起工具条，有了就由画面自己处理
                Color(AmbientView.base).onTapGesture { showsTools = false }
                pages { m, isCurrent in
                    FeedPager(model: m, isFront: isCurrent && isFront, scene: scenePhase, isClean: isClean && isCurrent, canZoom: fold == nil && !showsPanel && !writes,
                              // 键盘也算在 safe.bottom 里，画面不跟着它动
                              safe: UIEdgeInsets(top: safe.top, left: safe.leading, bottom: min(safe.bottom, 40), right: fold == nil || side == 0 ? rail : side),
                              // 面板直接盖在画面上，画面不动。只有半折时才分成两半，各占一边
                              systemRight: fold == nil || side == 0 ? rail : 0, obstruction: fold == nil ? 0 : below,
                              dock: docks ? safe.leading + 12 + Self.sideWidth + 12 : 0, closesOnTap: showsTools || fold == nil && showsPanel,
                              isScrollEnabled: isWide || fold != nil || !showsPanel,
                              onDoubleTap: { post, _ in
                                  guard !self.showsPanel else { return }
                                  self.opened(post)
                              }, onTap: tapped,
                              onSpread: { withAnimation(Self.shrink) { isClean = true; showsTools = false; readsAll = false } },
                              onZoom: { on in withAnimation(Self.shrink) { isZoomed = on } },
                              onExitClean: { withAnimation(Self.shrink) { isClean = false; isZoomed = false } },
                              topGap: showsChannels ? 50 : 0)
                }
                if !model.posts.isEmpty {
                    HeartLayer(hearts: hearts)
                }
                if isMain, router.stream == .nearby, Locator.shared.city == nil { CityMissing() } else { FeedPlaceholder(model: model) }
                if fold == nil, !theater, let post = model.current {
                    let box = CGSize(width: width, height: full)
                    let media = FeedCell.mediaSize(post, in: box, strip: rail).width
                    // 画面铺到系统栏底下时，玻璃条也跟着放宽；那一栏只占上半截
                    let strip = media > box.width - safe.trailing + 1 ? 0 : safe.trailing
                    VStack(spacing: 12) {
                        // 面板开着、正在拖进度时让画面干净
                        let hidesText = isClean || docks || scrub != nil || writes || post.live != nil
                        if !hidesText, !post.isGallery {
                            DanmakuSwitch(write: write).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6).padding(.bottom, -14).transition(.opacity)
                        }
                        if !hidesText, !post.words.isEmpty {
                            CaptionText(post: post, isOpen: readsAll, hit: $captionHit).id(post.id).padding(.horizontal, 6)
                                .padding(.trailing, !hasStrip && (width - 460) / 2 <= CornerButtons.width + 24 ? CornerButtons.width + 4 : 0).transition(.opacity)
                        }
                        if post.isGallery, !docks, !isClean { PageBar(clock: model.pool.clock).padding(.horizontal, 16).allowsHitTesting(false) }
                        if writes {
                            DanmakuBar { try await model.pool.sendDanmaku($0) } close: { withAnimation(.smooth(duration: 0.3)) { writes = false } }
                                .transition(.blurReplace)
                        } else if isWide {
                            dock(post, isOpen: docks, height: full - safe.top - 8 - Self.barBottom(safe))
                                .matchedTransitionSource(id: "panel", in: glass)
                                .transition(.blurReplace)
                        } else {
                            GlassBar(post: post, model: model, clean: clean, scrub: $scrub, burst: { hearts.pop(at: $0, size: 40) }) {
                                opened(post)
                                // 面板还没长出来，玻璃条就先淡掉
                                if post.live == nil { sheetHeight = full * Self.panelFraction }
                            }
                            .frame(width: clean?.width(post)).frame(maxWidth: .infinity)
                            .matchedTransitionSource(id: "panel", in: glass)
                            .transition(.blurReplace)
                        }
                    }
                    .animation(.smooth(duration: 0.25), value: post.id)
                    .animation(.smooth(duration: 0.2), value: scrub == nil)
                        // 竖屏视频两边空着的时候，玻璃条收在画面里面
                        .frame(maxWidth: isWide ? docks ? Self.sideWidth : 340 : barWidth(media, in: box.width - strip), alignment: .leading)
                        .padding(.horizontal, 12)
                        // 系统栏在左边时，面板要让开它；胶囊矮，碰不到
                        .padding(.leading, docks ? safe.leading : 0)
                        .padding(.trailing, isWide ? 0 : strip)
                        .padding(.bottom, Self.barBottom(safe))
                        // 宽屏放左下角，中间留给视频自带的字幕
                        // 下限写 0，尺寸就只跟屏幕走。不然展开的面板比安全区高，整层会被它撑住，画面铺不到屏幕底
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: isWide ? .bottomLeading : .bottom)
                        .opacity(sheetHeight > 40 || isSwiping ? 0 : 1)
                        .animation(.smooth(duration: 0.2), value: sheetHeight > 40 || isSwiping)
                }
                // 玻璃条被面板盖住，或者在半折的另一半时，图集的进度留在图下面
                if fold != nil || below > 40 || docks, model.current?.isGallery == true {
                    PageBar(clock: model.pool.clock).frame(maxWidth: 240).padding(.horizontal, 24)
                        .padding(.leading, docks ? Self.sideWidth + 12 + safe.leading : 0)
                        .padding(.trailing, fold == nil ? safe.trailing : side)
                        // 当书拿时底下还有进度条，让到它上面
                        .padding(.bottom, below > 40 ? below + 12 : docks ? Self.barBottom(safe) : Self.barBottom(safe) + 56)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
              }
              .gesture(SpeedHold(pool: model.pool, onMenu: { showsRateMenu = true }) {
                  model.current.map { !$0.isGallery && $0.live == nil } == true && !writes && !isClean
              })
              .overlay {
                  if showsRateMenu {
                      AweDefaultRateMenu(current: model.pool.rate,
                                         onSelect: { r in
                                             model.pool.rate = r
                                             showsRateMenu = false
                                         },
                                         onDismiss: { showsRateMenu = false })
                  }
              }
              if let fold, let post = model.current {
                  deck(post, in: fold.second, trailing: fold.isTabletop ? 0 : safe.trailing, holdsControls: fold.isTabletop,
                       bottom: max(min(safe.bottom, 40) - 12, 12))
                      // 工具条开着时，点评论这边也是先收起它
                      .overlay { if showsTools { Color.clear.contentShape(.rect).onTapGesture { showsTools = false } } }
                  if !fold.isTabletop {
                      // 当书拿：进度和前后翻放左页底下，和右页的输入框在一条线上。作者和文案右页里有，这里不重复
                      controls(post).padding(.horizontal, 16)
                          .padding(.bottom, Self.barBottom(safe))
                          .frame(width: fold.first.width, height: fold.first.height, alignment: .bottom)
                          .position(x: fold.first.midX, y: fold.first.midY)
                          .transition(.opacity)
                  }
              }
              // 顶部：当前频道的胶囊（居左，划动在胶囊里反馈切换）+ 搜索
              if showsChannels {
                  HStack(spacing: 10) {
                      ChannelBar(isSwiping: isSwiping)
                      Spacer(minLength: 8)
                      if canTheater, isWideVideo { theaterEntry }
                      Button { router.open(.search) } label: {
                          Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                              .frame(width: 40, height: 40).contentShape(.circle)
                              .glassEffect(.regular.tint(.black.opacity(0.07)), in: .circle)
                      }
                      .buttonStyle(.plain)
                      .accessibilityLabel("搜索")
                  }
                  .padding(.horizontal, 14)
                  .padding(.top, safe.top + 2)
                  .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
              } else if isMain, !theater {
                  StreamFlash(stream: router.stream, isSwiping: isSwiping)
                      .position(x: (width - safe.trailing + safe.leading) / 2, y: press.barY)
              }
              if !hasStrip, !isClean, !theater {
                  // 胶囊旁边放得下就和它齐平，放不下就在它上面；桌面那样立着时在上半屏的画面角上
                  let isBeside = (width - 460) / 2 > CornerButtons.width + 24
                  let bottom = fold.map { $0.first.maxY - 20 } ?? full - Self.barBottom(safe) - (isBeside ? 0 : 54 + 12)
                  // 主流「消息」挪进了工具条，右下角只剩工具按钮；其他地方仍是工具 + 返回
                  let corner = isMain ? CornerButtons.single : CornerButtons.size
                  CornerButtons(press: press, isOpen: isToolsUp, title: isMain ? nil : "返回", symbol: isMain ? nil : "chevron.backward",
                                isShown: sheetHeight <= 40 && !writes && scrub == nil) { router.back() }
                      .position(x: width - (isBeside ? 20 : 12) - CornerButtons.width / 2, y: bottom - corner.height / 2)
              }
              WatchTools(model: model, isMain: isMain, press: press, namesOnRight: press.center.x < width / 2,
                         room: hasStrip ? full - press.center.y - (isWide ? 0 : Self.barBottom(safe) + 54 - 10) : press.center.y, opensUp: !hasStrip, isOpen: $showsTools) { up in
                  isToolsUp = up
                  // 从底下长上来的面板会盖住工具条；停在旁边的不碍事
                  if up, !isWide { showsPanel = false }
              }
              .position(press.center)
              // 单独进来看的横屏视频：右上角放全屏入口（主流那条在频道栏旁边）
              if !isMain, canTheater, isWideVideo, fold == nil, !hasStrip, !theater, !isClean, !showsPanel, !writes, sheetHeight <= 40 {
                  theaterEntry
                      .padding(.trailing, 14).padding(.top, safe.top + 2)
                      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                      .transition(.opacity)
              }
              // 全屏观看：铺满+弹幕，点一下出退出和进度
              if theater, let post = model.current {
                  Color.clear.contentShape(.rect).ignoresSafeArea().onTapGesture { toggleTheaterBar() }
                  if theaterBar {
                      Button(action: leaveTheater) {
                          Image(systemName: "chevron.down")
                              .font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                              .frame(width: 44, height: 44).contentShape(.circle)
                              .glassEffect(.regular.tint(.black.opacity(0.12)), in: .circle)
                      }
                      .buttonStyle(.plain).accessibilityLabel("退出全屏")
                      .position(x: safe.leading + 12 + 22, y: safe.top + 12 + 22)
                      .transition(.opacity)
                      GlassBar(post: post, model: model, isCompact: true, scrub: $scrub) {}
                          .frame(maxWidth: 560)
                          .padding(.horizontal, safe.leading + 20)
                          .padding(.bottom, max(safe.bottom, 12) + 10)
                          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                          .transition(.move(edge: .bottom).combined(with: .opacity))
                  }
              }
            }
            // 转屏、折叠以后按钮换了地方
            .onChange(of: geo.frame(in: .global)) { showsTools = false }
            .onChange(of: geo.size.width > geo.size.height) { _, land in rotated(landscape: land) }
            .onChange(of: fold != nil) { _, on in if on { isClean = false } }
            .coordinateSpace(.named("watch"))
            .ignoresSafeArea()
            // 图文笔记：宽屏上一打开正文和评论就在旁边
            .onAppear { if model.opensDetail, isWide, fold == nil { showsPanel = true }; syncAllow() }
            .sheet(isPresented: Binding(get: { showsPanel && !isWide && fold == nil }, set: { if !$0 { showsPanel = false } })) {
                if let post = model.current {
                    PostPanel(post: post, model: model) { showsPanel = false }
                        // 面板上沿的位置：图集的进度条贴着它
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY - $0.safeAreaInsets.top } action: { top in
                            if showsPanel, !isClosing { sheetHeight = max(full - top, 0) }
                        }
                        // 不用 .large：到了那一档系统会在底下垫实色，就不透了
                        .presentationDetents([.fraction(Self.panelFraction), .fraction(0.98)])
                        .presentationDragIndicator(.visible)
                        .preferredColorScheme(.dark)
                        .quietSheet(dim: 0.28)
                        // 拉到全屏也不让系统在后面加黑，和半屏时一样透
                        .presentationBackgroundInteraction(.enabled)
                        .presentationContentInteraction(.scrolls)
                        .navigationTransition(.zoom(sourceID: "panel", in: glass))
                        .background { SheetClosing { closePanel() } }
                }
            }
        }
        .background(Color(AmbientView.base))
        .overlay {
            if isMain, isFront, !guideSeen, !model.posts.isEmpty, !theater, !isClean {
                GuideOverlay { guideSeen = true }.transition(.opacity)
            }
        }
        .immersive()
        .navigationBarBackButtonHidden()
        .navigationBarTitleDisplayMode(.inline)
        .onGeometryChange(for: Bool.self) { max($0.safeAreaInsets.leading, $0.safeAreaInsets.trailing) > 40 } action: { hasStrip = $0; showsTools = false }
        .toolbar {
            // 侧边最多两颗：私信有未读，一直看得见；别的都在工具里
            if hasStrip, !isClean, !theater {
                if isMain {
                    ToolbarItem(placement: .topBarTrailing) { Button("消息", systemImage: "bubble") { router.open(.messages) }.badge(router.allUnread) }
                } else {
                    ToolbarItem(placement: .topBarLeading) { Button("返回", systemImage: "chevron.backward", action: router.back) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: press.tap) {
                        Label {
                            Text(isToolsUp ? "收起工具" : "工具")
                        } icon: {
                            if !isToolsUp, Updater.shared.hasNews { Image(uiImage: ToolIcon.withNews) } else { Image(systemName: isToolsUp ? "xmark" : "slider.horizontal.3") }
                        }
                    }
                }
            }
        }
        .task(id: "\(isFront)|\(ObjectIdentifier(model))|\(Locator.shared.city?.code ?? "")") {
            guard isFront else { return }
            if isMain, router.stream == .nearby { await Locator.shared.locateIfNeeded() }
            await model.loadIfNeeded()
        }
        .background { BarPress(press: press).ignoresSafeArea() }
        .onChange(of: ObjectIdentifier(model)) {
            // 换了一条流
            showsPanel = false; showsTools = false; writes = false; readsAll = false; scrub = nil; isClean = false; showsRateMenu = false
        }
        .onChange(of: isFront) { _, front in
            if !front {
                showsPanel = false; showsTools = false; writes = false; showsRateMenu = false
                if theater { leaveTheater() } else { Orientation.shared.backToPortrait() }
            }
            syncAllow()
        }
        .onChange(of: model.current?.id) { writes = false; readsAll = false; showsTools = false; isZoomed = false; showsRateMenu = false; if !theater { syncAllow() } }
        .onDisappear { if isFront { Orientation.shared.backToPortrait() } }
        .onChange(of: showsPanel) { _, on in if on { showsTools = false } else { closePanel() } }
    }

    /// 主要的四条流横着排，一次划一条；别的地方点进来的就这一条
    @ViewBuilder private func pages(@ViewBuilder _ page: @escaping (FeedModel, Bool) -> some View) -> some View {
        if isMain {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(StreamOrder.shared.shown, id: \.self) { s in
                        let m = router.model(s)
                        ZStack {
                            Color(AmbientView.base).onTapGesture { showsTools = false }
                            if !m.posts.isEmpty { page(m, s == router.stream) } else if s != router.stream { ProgressView().controlSize(.large) }
                        }
                        .containerRelativeFrame([.horizontal, .vertical])
                        // 露出来就先拉好。还不知道在哪个城市的不在这里问
                        .task { if s != .nearby || Locator.shared.city != nil { await m.loadIfNeeded() } }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: Binding(get: { router.stream }, set: { if let s = $0, isFront { router.stream = s } }))
            .scrollIndicators(.hidden)
            .scrollDisabled(showsPanel || writes || showsTools || isClean)
            .onScrollPhaseChange { old, phase, at in
                isSwiping = phase == .interacting || phase == .decelerating
                // 已经在最前面了还往右拉：回首页
                if old == .interacting, phase != .interacting, at.geometry.contentOffset.x < -44 { router.back() }
            }
        } else if !model.posts.isEmpty {
            page(model, true)
        }
    }

    private static let shrink = Animation.spring(duration: 0.36, bounce: 0.14)
    private var clean: GlassBar.Clean? {
        guard isClean else { return nil }
        return .init(isZoomed: isZoomed) { withAnimation(Self.shrink) { isClean = false } } restore: { model.onUnzoom?() }
    }

    /// 宽屏上的胶囊和评论面板是同一块玻璃：点一下从原地往上长，收起来又缩回胶囊。
    /// 里面的东西贴着上沿走，头像和名字从胶囊里一路升到面板顶上
    private func dock(_ post: Post, isOpen: Bool, height: CGFloat) -> some View {
        let width: CGFloat = isOpen ? Self.sideWidth : clean?.width(post) ?? 340, shape = RoundedRectangle(cornerRadius: isOpen ? 32 : 27, style: .continuous)
        return ZStack(alignment: .topLeading) {
            if isOpen {
                // 一开始就按最终大小排好，长的过程里不重排
                PostPanel(post: post, model: model, isDocked: true) { withAnimation(.smooth(duration: 0.4)) { showsPanel = false } }
                    .frame(width: Self.sideWidth, height: height)
                    .transition(.opacity)
            } else {
                GlassBar(post: post, model: model, clean: clean, hasGlass: false, scrub: $scrub, burst: { hearts.pop(at: $0, size: 40) }) { opened(post) }
                    .frame(width: width)
                    .transition(.opacity)
            }
        }
        .frame(width: width, height: isOpen ? height : isClean ? 44 : 54, alignment: .topLeading)
        .clipShape(shape)
        .glassEffect(.regular.tint(.black.opacity(isOpen ? 0.28 : 0)), in: shape)
    }

    /// 半折时的另一半：上面一条进度和前后翻，下面是作品详情和评论。直接写在底色上，不再套卡片
    private func deck(_ post: Post, in area: CGRect, trailing: CGFloat, holdsControls: Bool, bottom: CGFloat) -> some View {
        VStack(spacing: 0) {
            if holdsControls { controls(post).padding(.horizontal, 16).padding(.top, 14) }
            PostPanel(post: post, model: model, isDocked: true, bottomGap: bottom) {}
        }
        .padding(.trailing, trailing)
        .frame(width: area.width, height: area.height)
        .position(x: area.midX, y: area.midY)
        .transition(.opacity)
    }

    /// 半折时的进度和前后翻
    private func controls(_ post: Post) -> some View {
        HStack(spacing: 10) {
            if writes {
                DanmakuBar { try await model.pool.sendDanmaku($0) } close: { withAnimation(.smooth(duration: 0.3)) { writes = false } }
            } else {
                if !post.isGallery, post.live == nil { DanmakuSwitch(write: write).padding(.trailing, -20) }
                GlassBar(post: post, model: model, isCompact: true, scrub: $scrub) {}
                step("上一条", "chevron.up", -1).disabled(model.index == 0)
                step("下一条", "chevron.down", 1)
            }
        }
    }

    private func step(_ name: String, _ symbol: String, _ by: Int) -> some View {
        Button(name, systemImage: symbol) { model.onStep?(by) }
            .labelStyle(.iconOnly).font(.system(size: 16, weight: .semibold)).buttonStyle(.plain)
            .frame(width: 44, height: 44).contentShape(.circle)
            .glassEffect(.regular, in: .circle)
    }

    /// 画面差不多和屏幕一样宽时，左右边跟画面对齐；画面窄就收在它里面
    private func barWidth(_ media: CGFloat, in stage: CGFloat) -> CGFloat {
        media > stage - 60 ? 460 : min(max(media - 24, 300), 460)
    }

    private func closePanel() {
        isClosing = true
        sheetHeight = 0
    }

    private func opened(_ post: Post) {
        isClosing = false
        if let room = post.live { router.open(.live(room, "panel", glass)) } else { withAnimation(.smooth(duration: 0.4)) { showsPanel = true } }
    }

    /// 面板收起来，玻璃条变成输入框
    private func write() {
        guard client.session == .signedIn else { router.showsLogin = true; return }
        DanmakuSettings.shared.isOn = true
        client.composeBegan()
        showsPanel = false
        withAnimation(.smooth(duration: 0.3)) { writes = true }
    }

    private func tapped(_ post: Post, at point: CGPoint) -> Bool {
        if showsTools { showsTools = false; return true }
        if isClean { return false }
        if writes { withAnimation(.smooth(duration: 0.3)) { writes = false }; return true }
        if showsPanel { withAnimation(.smooth(duration: 0.4)) { showsPanel = false }; return true }
        if let room = post.live { router.open(.live(room, "panel", glass)); return true }
        if captionHit.contains(point) { withAnimation(.smooth(duration: 0.3)) { readsAll.toggle() }; return true }
        return false
    }

    private func like(_ post: Post, at point: CGPoint) {
        guard post.live == nil else { return }
        guard client.session == .signedIn else { router.showsLogin = true; return }
        hearts.pop(at: point)
        Hearts.buzz()
        Reactions.of(post).setLike(true, post, client: client, router: router)
    }

    // MARK: 全屏观看

    /// 右上角那颗全屏入口（频道栏旁边和单独看时共用）
    private var theaterEntry: some View {
        Button { enterTheater() } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 40, height: 40).contentShape(.circle)
                .glassEffect(.regular.tint(.black.opacity(0.07)), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("全屏观看")
    }

    /// 点全屏：竖屏锁定也强制转横屏
    private func enterTheater() {
        guard canTheater else { return }
        showsTools = false; showsPanel = false; isClean = false
        withAnimation(Self.shrink) { theater = true }
        Orientation.shared.forceLandscape()
        revealTheaterBar()
    }

    /// 退出：转回竖屏，转到了 rotated(landscape:) 再把 theater 关掉，中途保持沉浸不闪一下宽屏
    private func leaveTheater() {
        theaterHideTask?.cancel()
        Orientation.shared.backToPortrait()
    }

    /// 转屏触发：横过来进全屏，竖回去退出
    private func rotated(landscape: Bool) {
        if landscape {
            guard canTheater, isFront, !theater else { return }
            withAnimation(Self.shrink) { theater = true }
            revealTheaterBar()
        } else if theater {
            theaterHideTask?.cancel()
            withAnimation(Self.shrink) { theater = false }
        }
    }

    private func toggleTheaterBar() {
        if theaterBar { theaterHideTask?.cancel(); withAnimation(.smooth(duration: 0.3)) { theaterBar = false } }
        else { revealTheaterBar() }
    }

    private func revealTheaterBar() {
        theaterHideTask?.cancel()
        withAnimation(.smooth(duration: 0.25)) { theaterBar = true }
        theaterHideTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            if !Task.isCancelled { withAnimation(.smooth(duration: 0.3)) { theaterBar = false } }
        }
    }

    /// 根据当前这条是不是横屏视频，放开/收起横屏；在全屏态就按住横屏。只有在最前面的那页管方向
    private func syncAllow() {
        guard isFront else { return }
        guard canTheater else { Orientation.shared.backToPortrait(); return }
        if theater { Orientation.shared.forceLandscape() }
        else { Orientation.shared.allowLandscape(isWideVideo) }
    }
}

/// 系统面板开始关的那一刻就通知，SwiftUI 的 isPresented 要等关完才变
private struct SheetClosing: UIViewControllerRepresentable {
    let action: () -> Void
    func makeUIViewController(context: Context) -> Probe { Probe() }
    func updateUIViewController(_ vc: Probe, context: Context) { vc.action = action }

    final class Probe: UIViewController {
        var action: (() -> Void)?
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard let c = transitionCoordinator, c.isInteractive else { fire(); return }
            // 手指还按着时先不算，松手并且确定要关才通知
            c.notifyWhenInteractionChanges { [weak self] ctx in if !ctx.isCancelled { self?.fire() } }
        }
        /// 这个回调里系统关着动画，下一轮再动
        private func fire() { DispatchQueue.main.async { [action] in action?() } }
    }
}
