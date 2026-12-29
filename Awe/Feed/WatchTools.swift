// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import SwiftUI

/// 看视频时角上那颗按钮里的工具：搜索，和这条作品的播放设置
struct WatchTools: View {
    let model: FeedModel
    /// 四条主要的流：没有返回键，回首页和「我」放在这里
    let isMain: Bool
    let press: ToolPress
    let namesOnRight: Bool
    let room: CGFloat
    let opensUp: Bool
    @Binding var isOpen: Bool
    let onShow: (Bool) -> Void
    @Environment(AweClient.self) private var client
    @Environment(Router.self) private var router
    @AppStorage(AweMute.mutedKey) private var muted = false

    var body: some View { ToolStrip(items: items, press: press, namesOnRight: namesOnRight, room: room, opensUp: opensUp, isOpen: $isOpen, onShow: onShow) }

    private var items: [ToolItem] {
        let search = ToolItem(title: "搜索", symbol: "magnifyingglass", action: .run { router.open(.search) })
        let home = ToolItem(title: "首页", symbol: "square.grid.2x2", action: .run(router.back))
        let settings = ToolItem(title: "设置", symbol: "gearshape", action: .run { router.open(.settings) })
        let me = ToolItem(title: "我", symbol: "person", action: .run { router.open(.me) })
        // 数据流没有下拉刷新，换一批放这里
        let refresh = ToolItem(title: "刷新", symbol: "arrow.clockwise", action: .run { Task { await model.reload() } })
        let mute = ToolItem(title: muted ? "取消静音" : "静音", symbol: muted ? "speaker.slash.fill" : "speaker.wave.2", action: .run {
            let next = !AweMute.isMuted
            AweMute.setMuted(next)
            router.say(next ? "已静音" : "已取消静音")
        })
        let head = isMain ? [refresh, home, me, search] : [search]
        // 主流没有右下角的消息按钮了，挪进工具条；未读直接显示数字
        let inbox = ToolItem(title: "消息", symbol: "bubble", badge: router.allUnread, action: .run { router.open(.messages) })
        let tail = isMain ? [inbox, settings] : [settings]
        guard let post = model.current, post.live == nil else { return head + [mute] + tail }

        let tools = PostTools(post: post, model: model, client: client, router: router)
        let download = ToolItem(title: "下载", symbol: "square.and.arrow.down", action: .run(tools.save))
        if post.isGallery {
            return head + [
                    download,
                    ToolItem(title: "不感兴趣", symbol: "hand.thumbsdown", action: .run(tools.dislike))] + tail
        }
        // 长按画面现在是默认倍速菜单，听抖音等入口放回工具条
        return head + [
            download,
            ToolItem(title: "听抖音", symbol: "headphones", action: .run {
                isMain ? router.listen(router.stream) : router.listen(model)
            }),
            mute,
        ] + tail
    }
}

/// 对一条作品能做的事，工具条和面板里的「更多」共用
@MainActor
struct PostTools {
    let post: Post
    let model: FeedModel
    let client: AweClient
    let router: Router

    /// 默认倍速档位，外加当前档（自定义倍速可能不在预设里）
    var rates: [Float] { Set(AwePlaybackRates.presets.map(Float.init) + [model.pool.rate]).sorted() }

    func save() {
        router.say("正在保存")
        Task {
            do { try await PhotoSaver.save(post); router.say("已保存到相册") } catch { router.handle(error) }
        }
    }

    func dislike() {
        guard client.session == .signedIn else { router.showsLogin = true; return }
        model.remove(post)
        Task { do { try await client.notInterested(post); router.say("将减少推荐此类内容") } catch { router.handle(error) } }
    }
}
