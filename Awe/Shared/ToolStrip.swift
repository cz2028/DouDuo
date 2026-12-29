// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// 工具条上的一格
struct ToolItem: Identifiable {
    enum Action {
        case run(() -> Void)
        /// 每次弹出时现取，勾选的总是最新的
        case menu(() -> [UIMenuElement])
    }
    let title: String
    let symbol: String
    /// 有字就写字，不画图标
    var text: String?
    /// 角上点一颗小红点
    var hasNews = false
    /// 角上显示未读数字（优先于小红点）
    var badge = 0
    let action: Action
    var id: String { title }
}

/// 按在工具按钮上的手指。按钮在系统工具栏里，由 BarPress 接了触摸，从这里告诉工具条
@MainActor
@Observable
final class ToolPress {
    /// 按钮的中心，从屏幕左上角算起。每次按下去现取
    var center = CGPoint.zero
    /// 按住了，或者已经滑开了：松手就选中指着的那格
    fileprivate var isHolding = false
    /// 右下角那颗在哪。空着就是按钮在侧栏里，或者现在不让按
    @ObservationIgnored var corner: CGRect?
    /// 写在画面顶上的字放在这条线上
    var barY: CGFloat = 48
    fileprivate var moved = CGSize.zero
    fileprivate var taps = 0
    fileprivate var drops = 0
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored var locate: () -> CGRect? = { nil }
    /// 上一次按到的工具栏按钮在哪。系统说不出按钮位置时用它
    @ObservationIgnored var touched: CGPoint?

    /// 旁白、键盘直接点了按钮，没有手指
    func tap() {
        if let f = locate(), !f.isEmpty { center = CGPoint(x: f.midX, y: f.midY) } else if let touched { center = touched }
        taps += 1
    }

    func changed(_ state: UIGestureRecognizer.State, _ moved: CGSize) {
        self.moved = moved
        switch state {
        case .began:
            timer = Task { try? await Task.sleep(for: .milliseconds(180)); if !Task.isCancelled { isHolding = true } }
            return
        case .changed:
            if hypot(moved.width, moved.height) > 12 { isHolding = true }
            return
        case .ended: if isHolding { drops += 1 } else { taps += 1 }
        default: isHolding = false
        }
        timer?.cancel()
    }
}

/// 从工具栏按钮底下垂下来的一条玻璃，图标竖着排。Duo 上正好落在侧栏里，不挡画面。
/// 点一下放下来，再点或点画面收起；按住往下滑到想要的那格松手也行。选完就收
struct ToolStrip: View {
    let items: [ToolItem]
    let press: ToolPress
    /// 按钮靠左边时，名字写在右边
    var namesOnRight = false
    /// 从按钮中心到展开那头的屏幕边有多高，放不下就每格矮一点
    var room: CGFloat = .infinity
    /// 按钮在右下角时往上展开
    var opensUp = false
    @Binding var isOpen: Bool
    /// 放下来和收起，按住的时候也算
    var onShow: (Bool) -> Void = { _ in }
    /// 按住选中的是菜单，松手后由它自己弹出来
    @State private var menu: String?

    private static let width: CGFloat = 48
    private var cellHeight: CGFloat { min(46, (room - Self.drop - 14) / CGFloat(max(items.count, 1))) }
    /// 从按钮中心到第一格上沿
    private static let drop: CGFloat = 36
    private var height: CGFloat { CGFloat(items.count) * cellHeight + 2 }
    private var isShown: Bool { isOpen || press.isHolding }
    /// 手指正指着第几格
    private var target: Int? { press.isHolding ? pointed(by: press.moved) : nil }

    var body: some View {
        ZStack {
            if isShown {
                strip.transition(.modifier(active: Unroll(amount: 0, isUp: opensUp), identity: Unroll(amount: 1, isUp: opensUp)))
                if let target, items.indices.contains(target) { name(target) }
            }
        }
        .frame(width: Self.width, height: height)
        .offset(y: (opensUp ? -1 : 1) * (Self.drop + height / 2))
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isShown)
        .animation(.spring(response: 0.22, dampingFraction: 0.8), value: target)
        .sensoryFeedback(.selection, trigger: target) { _, new in new != nil }
        .sensoryFeedback(.impact(weight: .light), trigger: isShown)
        .onChange(of: isShown) { _, on in onShow(on) }
        .onChange(of: press.taps) { isOpen.toggle() }
        .onChange(of: press.drops) {
            let picked = pointed(by: press.moved).map { items[$0] }
            // 菜单是从那一格上弹出来的，等它关了再收
            if case .menu = picked?.action { isOpen = true; menu = picked?.id } else { isOpen = false }
            press.isHolding = false
            if case .run(let run) = picked?.action { run() }
        }
    }

    private var strip: some View {
        VStack(spacing: 0) { ForEach(Array(items.enumerated()), id: \.element.id) { i, item in cell(item, isTarget: target == i) } }
            .background(alignment: .top) {
                if let target { Circle().fill(.white).frame(width: 38, height: 38).offset(y: CGFloat(target) * cellHeight + (cellHeight - 38) / 2 + 1) }
            }
            .frame(width: Self.width, height: height)
            .glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder private func cell(_ item: ToolItem, isTarget: Bool) -> some View {
        Group {
            switch item.action {
            case .run(let run): Button { isOpen = false; run() } label: { glyph(item, isTarget) }.buttonStyle(.plain)
            case .menu(let make):
                glyph(item, isTarget).overlay { MenuButton(name: item.title, make: make, opens: Binding(get: { menu == item.id }, set: { if !$0 { menu = nil } })) { isOpen = false } }
            }
        }
        // 按住的时候触摸归上面的按钮
        .allowsHitTesting(isOpen)
        .accessibilityLabel(item.title)
    }

    private func glyph(_ item: ToolItem, _ isTarget: Bool) -> some View {
        Group {
            if let text = item.text { Text(text).font(.system(size: 13, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).padding(.horizontal, 4) }
            else { Image(systemName: item.symbol).font(.system(size: 17, weight: .medium)) }
        }
        .overlay(alignment: .topTrailing) {
            if item.badge > 0 {
                Text(item.badge > 99 ? "99+" : "\(item.badge)").font(.system(size: 10, weight: .semibold)).monospacedDigit().foregroundStyle(.white)
                    .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16).background(Color.brand, in: .capsule).fixedSize().offset(x: 9, y: -6)
            } else if item.hasNews {
                NewsDot().offset(x: 3, y: -4)
            }
        }
        .foregroundStyle(isTarget ? .black : .white)
        .frame(width: Self.width, height: cellHeight)
        .contentShape(.rect)
    }

    private func name(_ i: Int) -> some View {
        Text(items[i].title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
            .shadow(color: .black.opacity(0.75), radius: 4, y: 1)
            .fixedSize()
            .frame(width: 0, alignment: namesOnRight ? .leading : .trailing)
            .offset(x: (namesOnRight ? 1 : -1) * (Self.width / 2 + 10), y: (CGFloat(i) + 0.5) * cellHeight - height / 2 + 1)
            .allowsHitTesting(false).accessibilityHidden(true)
            .transition(.opacity)
    }

    /// 只看高低，左右偏一点没关系。还在按钮上，或者滑出头了，就是没选
    private func pointed(by t: CGSize) -> Int? {
        // 往上展开时，最上面那格离按钮最远
        let y = opensUp ? height + t.height + Self.drop : t.height - Self.drop
        guard y > (opensUp ? -24 : -8), y < height + (opensUp ? 8 : 24), abs(t.width) < 110 else { return nil }
        return min(max(Int(y / cellHeight), 0), items.count - 1)
    }
}

/// 从按钮那头展开
private struct Unroll: ViewModifier, Animatable {
    var amount: CGFloat
    let isUp: Bool
    var animatableData: CGFloat { get { amount } set { amount = newValue } }
    func body(content: Content) -> some View {
        content.mask(alignment: isUp ? .bottom : .top) { Capsule().scaleEffect(y: max(amount, 0.01), anchor: isUp ? .bottom : .top) }
            .opacity(min(amount * 2, 1)).offset(y: (amount - 1) * (isUp ? -14 : 14))
    }
}

/// 系统工具栏里的按钮只认一张图，红点要画进图里
enum ToolIcon {
    @MainActor static let withNews: UIImage = {
        let symbol = UIImage(systemName: "slider.horizontal.3", withConfiguration: UIImage.SymbolConfiguration(textStyle: .body, scale: .large))!.withTintColor(.white, renderingMode: .alwaysOriginal)
        let gap: CGFloat = 3, d = NewsDot.size, box = CGSize(width: symbol.size.width + gap * 2, height: symbol.size.height + gap * 2)
        return UIGraphicsImageRenderer(size: box).image { c in
            symbol.draw(at: CGPoint(x: gap, y: gap))
            UIColor(Color.brand).setFill()
            c.cgContext.fillEllipse(in: CGRect(x: box.width - d, y: 0, width: d, height: d))
        }.withRenderingMode(.alwaysOriginal)
    }()
}

/// 盖在图标上的透明按钮，点了弹系统菜单。SwiftUI 的 Menu 不能从代码里弹开，按住松手的时候用不了
private struct MenuButton: UIViewRepresentable {
    let name: String
    let make: () -> [UIMenuElement]
    @Binding var opens: Bool
    /// 选了，或者没选就关了
    let closed: () -> Void

    final class Button: UIButton {
        var closed: () -> Void = {}
        override func contextMenuInteraction(_ i: UIContextMenuInteraction, willEndFor c: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(i, willEndFor: c, animator: animator)
            closed()
        }
    }
    final class Coordinator { var make: () -> [UIMenuElement] = { [] } }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Button {
        let b = Button(type: .custom), c = context.coordinator
        b.showsMenuAsPrimaryAction = true
        b.overrideUserInterfaceStyle = .dark
        b.menu = UIMenu(children: [UIDeferredMenuElement.uncached { $0(c.make()) }])
        return b
    }

    func updateUIView(_ b: Button, context: Context) {
        context.coordinator.make = make
        b.closed = closed
        b.accessibilityLabel = name
        guard opens else { return }
        DispatchQueue.main.async {
            opens = false
            // 不在窗口里时弹菜单，系统会直接崩
            if b.window != nil { b.performPrimaryAction() }
        }
    }
}
