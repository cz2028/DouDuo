# Awe 上游同步清单（awe-based 分支）

> 源项目：[huami1314/Awe](https://github.com/huami1314/Awe)。`awe-based` 分支基于它移植了 DouDuo 的定制功能。
> 每次同步上游源码后，**必须逐项确认下面 9 项还在**；被上游覆盖或删掉的，要按「补法」补回来，直到检查脚本全部通过。
> 对应检查脚本：`scripts/awe-sync-check.py`；自动化入口见下方「怎么自动跑」。

## 怎么自动跑

- **第一次使用**（每份本地克隆只需一次）：`sh scripts/install-git-hooks.sh`
  安装了 `post-merge`、`post-rewrite`、`post-checkout` 钩子。之后每次 `git merge` / `git pull` / `git rebase` / 切回 `awe-based`，都会自动运行必补功能检查并打印结果。
- **一键同步上游**（fetch + merge + 自动检查）：`sh scripts/sync-awe-upstream.sh`
  遇到冲突会停下并提示按本清单解决；合并成功后自动跑完整检查，缺项时退出码为 1。
- **只跑检查**：`python3 scripts/awe-sync-check.py`（`--quiet` 只输出缺失项）
- **CI 双保险**：`.github/workflows/awe-must-have.yml` 在 `Awe/**` 或 `Packages/**` 变动推送/PR 时自动跑同一脚本（不占 Xcode 构建队列）。

## 同步上游推荐流程

- [ ] 1. 确认当前在 `awe-based` 分支，工作区干净：`git status`
- [ ] 2. 运行 `sh scripts/sync-awe-upstream.sh`（或 `git fetch` 上游后 `git merge`，钩子会自动跑检查）
- [ ] 3. 有冲突时：冲突文件**优先保留下方 9 项定制**，其余接受上游；解决后 `git add -A && git commit`
- [ ] 4. 如果合并把某些定制文件整块覆盖了，对照「检查脚本报告」逐项按「补法」补回
- [ ] 5. 重跑 `python3 scripts/awe-sync-check.py`，确认 **9/9 项全部通过**
- [ ] 6. 检查 `project.yml` 的版本号与 `CHANGELOG.md`，确认无误后提交；需要出包再升版本、打 `awe-vX.Y.Z` 标签构建

## 9 项必补功能清单

| # | 功能 | 关键文件（awe-based） | 必须保留的行为 | 被覆盖时怎么补 |
|---|------|----------------------|----------------|----------------|
| 1 | 双击打开评论区 | `Awe/Feed/WatchScreen.swift`、`FeedPager.swift`、`PostPanel.swift` | 双击画面调用 `onDoubleTap` → `opened(post)` 打开评论面板/直播间（不点赞）；已打开面板时不重复触发。原版双击是点赞。 | 在 `FeedPager` 保留 `onDoubleTap` 属性和 `cell.onDoubleTap` 透传；`WatchScreen` 的 `onDoubleTap` 闭包保留 `guard !self.showsPanel` + `self.opened(post)`。 |
| 2 | 现在的彩虹进度条 | `Awe/Feed/RainbowStroke.swift`、`Awe/Feed/GlassBar.swift` | 玻璃胶囊外圈画彩虹进度：一条闭合 capsule 路径，上弧 `[0, 0.5v]` 从左到右、下弧 `[0.5, 0.5+0.5v]` 从右到左，两股同时合拢、满进度首尾相连；`2 组 conic 渐变 + 纯白描边柔光`，缓存 bounds，减弱动态效果时不转（8s 流光）；去掉原版白色进度填充 `BarFill`；长按胶囊左右拖动可调进度。 | 从提交历史恢复 `RainbowStroke.swift`（主线参考 `DouDuo/DYConceptChrome.swift` 的 `DYRainbowCapsuleView`），在 `GlassBar` 的 `.overlay` 挂 `AweRainbowCapsule(clock:scrub:active:)`，删除 `BarFill`。 |
| 3 | 现在的倍速逻辑 | `Awe/Feed/PlaybackRates.swift`、`SpeedHold.swift`、`WatchScreen.swift`、`GlassBar.swift`、`Awe/Profile/SettingsScreen.swift` | 长按画面弹默认 8 档菜单 `[0.1, 0.5, 0.75, 1, 1.25, 1.5, 2, 3]`（`AweDefaultRateMenu`）；倍速按钮点按按自定义档位循环，自定义档用减号 `-` 分隔（兼容全角），存 `douyin_custom_rate_v1`，范围 0.1~4.0，设置页可填；两者共用 `pool.rate`；不恢复原版长按 2× / 轮盘。 | 恢复 `PlaybackRates.swift`、`SpeedHold.swift` 的 `onMenu()`、`WatchScreen` 的 `showsRateMenu`/`AweDefaultRateMenu`、`GlassBar.cycleRate`、设置页「播放倍速」分组。 |
| 4 | 视频竖屏比例三档 | `Awe/Feed/PlaybackRates.swift`（`AwePortraitMix`）、`PortraitMix.swift`、`FeedModel.swift`、`SettingsScreen.swift` | 设置三档：100% 竖屏 / 70% 竖屏 / 抖音推荐顺序，key `douyin_portrait_mix_v1`（rawValue 2/1/0，与主线一致）；`PortraitMixQueue` 按比例穿插，同方向保序；`FeedModel` 接候选池，`loadMore` 先从池里取、不足用 `relaxed: true` 兜底，避免加载几条后滑不动；切换比例 `remixUpcoming()` 重排后面的作品。 | 恢复 `AwePortraitMix` 与三档 `Picker`；恢复 `PortraitMix.swift` 和 `FeedModel` 里的 `mix` 接入、`loadMore` 的 `relaxed: true`、`remixUpcoming()`。 |
| 5 | 按钮栏的隐藏逻辑 | `WatchScreen.swift`、`CornerButtons.swift`、`WatchTools.swift`、`Awe/Shared/ToolStrip.swift` | 评论面板打开（`sheetHeight > 40`）、写弹幕（`writes`）、拖动进度（`scrub != nil`）、清屏、横屏全屏时右下角按钮隐藏且不接收触摸：`isShown: sheetHeight <= 40 && !writes && scrub == nil`；`CornerButtons` 隐藏时 `press.corner = nil`；顶部频道栏（含全屏入口、搜索）默认隐藏，点右侧工具按钮展开工具条时同步显示、收起工具条同步隐藏：`showsTopBar = showsChannels && (showsTools || isToolsUp) && scrub == nil`，`.opacity(showsTopBar ? 1 : 0)` + `.allowsHitTesting(showsTopBar)`，`topGap` 同步；文案按条件隐藏；底部玻璃条 `sheetHeight > 40 || isSwiping` 时淡出。主流「消息」进工具条（未读显示数字角标），工具条有「下载」按钮，右下角只留单颗工具按钮；非主流保留「工具 + 返回」。 | 恢复 `isShown` 条件与 `.opacity` 淡出、顶部栏 `showsTopBar` 与右侧工具条同步显隐、`CornerButtons` 的 `isShown`/`title: String?`/`press.corner`、`WatchTools` 的消息与下载入口、`ToolStrip.badge`。若维持主线概念模式折叠逻辑，参考主线 `DouDuo/DYConceptChrome.swift` 的 `DYConceptFoldState`。 |
| 6 | 静音逻辑（打开时默认静音） | `Packages/AweCore/Sources/AweCore/Media/AweMute.swift`、`AudioSession.swift`、`PlayerPool.swift`、`LivePlayer.swift`、`DYLiveFLV.swift`、`Awe/AweApp.swift`、`SettingsScreen.swift`、`WatchTools.swift` | 设置项「打开时默认静音」存 `douyin_launch_muted_v1`；启动 `AweMute.apply()` 时若开着则把 `douyin_muted_v1` 置 true；静音时音频会话 `.playback`/`.moviePlayback` + `.mixWithOthers` 不打断别的音乐，取消静音恢复独占；按音量键解除静音（路由变化 0.6s 内不算）；工具条提供静音开关；`PlayerPool` 同步 `isMuted`，直播 `LivePlayer`/`DYLiveFLV` 走 `setMuted`。 | 恢复 `AweMute.swift`、`AudioSession` 的 `AweMute.sessionOptions`、`AweApp` 启动调用、设置页开关、`WatchTools` 静音按钮、`PlayerPool.applyMute()` 与 `LivePlayer`/`DYLiveFLV.setMuted`；key 保持与主线一致。 |
| 7 | 推荐里插入直播间开关 | `Packages/AweCore/Sources/AweCore/Public/FeedLive.swift`、`AweClient.swift`、`Bridge/DouyinBridge.swift`、`Awe/Profile/SettingsScreen.swift`、`Awe/Feed/FeedModel.swift`、`PortraitMix.swift` | 设置项「推荐里插入直播间」存 `douyin_feed_live_v1`（与主线同 key，默认 true）；打开推荐混播直播卡（`PlayerPool` 原生走 `tune(room)` 播放，`LivePlayer` 跟随静音），关闭推荐只出短视频；切换开关立即生效：`FeedModel.applyLivePreference()` 关时清 `mix.removeLives()` 与当前条后面的直播、补足视频，开时 `insertLivesAhead()` 补最多 2 张直播卡到当前条后面（正在看的不动）。 | 恢复 `FeedLive.swift`、`AweClient.recommended()` 的 `liveOn` 过滤、设置页 Toggle（含 `onChange` 调 `router.recommended.applyLivePreference()`）、`FeedModel` 的 `applyLivePreference`/`insertLivesAhead`、`PortraitMixQueue.removeLives`；确认 `DouyinBridge.tabFeedJS` 的 `mapLiveCard` 没被上游删掉。 |
| 8 | 推荐视频时效与去重放宽 | `Packages/AweCore/Sources/AweCore/Public/FeedFreshness.swift`、`AweClient.swift`、`Resume.swift`、`Awe/Feed/FeedModel.swift`、`PortraitMix.swift`、`Awe/Profile/SettingsScreen.swift` | 设置项「推荐视频时效」存 `douyin_feed_max_age_days_v1`（不限 / 3 / 7 / 30 / 90 天，默认不限）；选了天数则 `AweClient.recommended()` 按 `Post.published` 多拉最多 8 批凑够 10 条，全过期退回最新一批按发布时间降序避免断粮；直播卡与无发布时间作品不受影响；`FeedModel` 兜底优先未看过、按发布时间从新到旧，最后才放看过的，`Seen.limit = 5000`；切换时效 `applyFreshnessPreference()` 立即清理当前条后过期作品与候选池并补足。 | 恢复 `FeedFreshness.swift`、`AweClient.recommended()` 的 `AweFeedFreshness.isFresh` / `bestBatch` 兜底、设置页 Picker（含 `onChange` 调 `applyFreshnessPreference`）、`FeedModel` 的 `backlog` 排序与 `applyFreshnessPreference`、`PortraitMixQueue.removeStale`、`Seen.limit = 5000`；确认 `DouyinBridge.mapA` 仍解析 `publishedAt`（`create_time`）。 |
| 9 | 首屏加载优化 | `Awe/AweApp.swift`、`Awe/Feed/FeedModel.swift`、`WatchScreen.swift`、`Awe/Wall/WallScreen.swift`、`Packages/AweCore/Sources/AweCore/Public/AweClient.swift`、`Resume.swift` | 启动即后台 `AweClient.warmUpGuest()` 预热游客 cookie；推荐首批并行拉 3 批（开时效时 2 批），够 4 条就先出画面，不足再补 2 批；关注/附近/直播只在进入对应频道时加载，推荐界面完全不预载其它频道；后台通知/更新/表情延后 3 秒以上；缓存放宽到 24 小时 / 8 条，冷启动先显示缓存再后台换新。 | 恢复 `AweApp.init` 预热与延迟、`AweClient.warmUpGuest`、`FeedModel.recommended` 的 `withTaskGroup` 并行预拉与 `round > 0, out.count >= 4`、`WatchScreen.pages` 的 2.5 秒延后、`FeedModel.settled` 的 `.prefix(8)`、`PostStore.load` 的 `< 86400`。 |

## 检查脚本覆盖点速查

| # | 检查项 | 关键标记 |
|---|--------|----------|
| 1 | 双击打开评论区 | `FeedPager.swift`: `var onDoubleTap` / `cell.onDoubleTap`；`WatchScreen.swift`: `onDoubleTap: { post, _ in`、`guard !self.showsPanel`、`self.opened(post)` |
| 2 | 彩虹进度条 | `RainbowStroke.swift`: `AweRainbowCapsule` / `AweRainbowCapsuleView` / `capsulePath(` / 起点 `0`、`0.5` / `startFraction + 0.5 * v` / 减弱动态效果 / 8s；`GlassBar.swift`: `AweRainbowCapsule(clock: model.pool.clock, scrub: scrub`，且不含 `BarFill` |
| 3 | 倍速逻辑 | `PlaybackRates.swift`: `AwePlaybackRates`、`douyin_custom_rate_v1`、8 档 `presets`、`AweDefaultRateMenu`、`parseList`、`next`；`SpeedHold.swift`: `onMenu()`；`WatchScreen` 的 `SpeedHold` / `AweDefaultRateMenu`；`GlassBar`: `AwePlaybackRates.next`；设置页保存入口 |
| 4 | 竖屏比例三档 | `AwePortraitMix` 三个 case（2/1/0）与 `douyin_portrait_mix_v1`；`PortraitMixQueue` 的 `take(...relaxed:)` / `remix`；`FeedModel` 的 `PortraitMixQueue()` / `loadMore` / `relaxed: true` / `remixUpcoming`；设置页 Picker |
| 5 | 按钮栏隐藏逻辑 | `WatchScreen`: `isShown: sheetHeight <= 40 && !writes && scrub == nil`、`showsTopBar = showsChannels && (showsTools || isToolsUp) && scrub == nil`、`.opacity(showsTopBar ? 1 : 0)`、`.allowsHitTesting(showsTopBar)`、`topGap: showsTopBar ? 50 : 0`、`hidesText`、`showsChannels`、底部淡出、主流单按钮；`CornerButtons`: `isShown`、`press.corner = isShown ? frame : nil`；`WatchTools`: 消息角标与下载；`ToolStrip`: `badge` |
| 6 | 静音逻辑 | `AweMute`: 两个 key、`mixWithOthers`、启动静音、`watchVolumeKeys`、路由 0.6s；`AudioSession`: `AweMute.sessionOptions`；`AweApp`: `AweMute.apply()`；设置页 Toggle；`WatchTools` 静音；`PlayerPool` 同步；`LivePlayer` / `DYLiveFLV.setMuted` |
| 7 | 推荐里插入直播间开关 | `FeedLive.swift`：`AweFeedLive` / `douyin_feed_live_v1` / 默认 true；`AweClient.recommended`：`liveOn` / `liveOn || $0.live == nil`；`DouyinBridge`：`mapLiveCard`；设置页：`@AppStorage(AweFeedLive.key)`、`Toggle("推荐里插入直播间"`、`applyLivePreference()`；`FeedModel`：`applyLivePreference` / `insertLivesAhead` / `mix?.removeLives()`；`PortraitMix`：`removeLives` |
| 8 | 推荐视频时效与去重放宽 | `FeedFreshness.swift`：`AweFeedFreshness` / `douyin_feed_max_age_days_v1` / `options = [0, 3, 7, 30, 90]` / `isFresh`；`AweClient.recommended`：`maxAge == nil ? 3 : 8` / `isFresh(p)` / `bestBatch.sorted`；设置页：`@AppStorage(AweFeedFreshness.key)` / `Picker("推荐视频时效"` / `applyFreshnessPreference()`；`FeedModel`：`applyFreshnessPreference` / `backlog + last`；`PortraitMix`：`removeStale`；`Resume`：`limit = 5000` |
| 9 | 首屏加载优化 | `AweApp`：`warmUpGuest()` / `.seconds(3)`；`AweClient`：`public static func warmUpGuest()`；`FeedModel`：`withTaskGroup(of: (Int, [Post]).self)` / `if round > 0, out.count >= 4` / `.prefix(8)`；`WatchScreen`：`task(id: router.stream == s)` / `guard router.stream == s`；`WallScreen`：`task(id: isCurrent)` / `guard old != nil, router.stream == .nearby`；`Resume`：`Date.now.timeIntervalSince(at) < 86400` |

> 检查脚本按「文件存在 + 关键代码片段」判断，属于静态自检；每次同步后仍需真机验证双击、彩虹进度、倍速、穿插、隐藏、静音的实际效果，并通过 `awe-v*` 构建出包（直播开关、视频时效需额外验证开/关两种状态下的推荐流）。
