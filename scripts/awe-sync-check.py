#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Awe 上游同步必补功能检查。

同步 huami1314/Awe 上游源码后，检查 9 项定制功能是否还在：
  1. 双击打开评论区
  2. 现在的彩虹进度条（底部玻璃胶囊外圈）
  3. 现在的倍速逻辑
  4. 视频竖屏比例三档
  5. 按钮栏的隐藏逻辑
  6. 静音逻辑（打开时默认静音）
  7. 推荐里插入直播间开关
  8. 推荐视频时效与去重放宽
  9. 首屏加载优化（游客预热 / 并行预拉 / 按频道加载 / 缓存放宽）

用法：
    python3 scripts/awe-sync-check.py            # 输出完整清单
    python3 scripts/awe-sync-check.py --quiet    # 只报缺失项（git 钩子用）
    python3 scripts/awe-sync-check.py --root DIR # 检查其它目录（测试用）

退出码：0 = 全部通过；1 = 有缺失。
清单与手动补法：docs/AWE_SYNC_CHECKLIST.md
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# 兼容 Windows 控制台 / 重定向时输出中文
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

HERE = Path(__file__).resolve().parent.parent
REPORT = "docs/AWE_SYNC_CHECKLIST.md"
_WS = re.compile(r"\s+")


ITEMS = [
    {
        "no": 1,
        "title": "双击打开评论区",
        "summary": "双击画面打开评论面板，不再点赞；已打开面板时不重复触发；直播走 opened 进直播间。",
        "checks": [
            {
                "file": "Awe/Feed/FeedPager.swift",
                "label": "双击回调从 cell 透传到上层",
                "all": ["var onDoubleTap", "cell.onDoubleTap"],
            },
            {
                "file": "Awe/Feed/PostPanel.swift",
                "label": "评论面板文件还在",
                "all": [],
            },
            {
                "file": "Awe/Feed/WatchScreen.swift",
                "label": "双击接到 opened(post)（打开评论/直播间），带防重复判断",
                "all": [
                    "onDoubleTap: { post, _ in",
                    "guard !self.showsPanel",
                    "self.opened(post)",
                ],
            },
        ],
        "fix": "WatchScreen 的 FeedPager 闭包里保留 onDoubleTap → opened(post)，不要退回原版双击点赞；"
               "FeedPager 保留 onDoubleTap 属性和 cell.onDoubleTap 透传；直播由 opened 里的 post.live 分支处理。",
    },
    {
        "no": 2,
        "title": "现在的彩虹进度条（底部玻璃胶囊外圈）",
        "summary": "玻璃胶囊外框画彩虹进度：上下两股同时从左右中点出发、反向合拢，满进度首尾相连；去掉原版白色进度填充。",
        "checks": [
            {
                "file": "Awe/Feed/RainbowStroke.swift",
                "label": "彩虹外圈组件存在（SwiftUI 包装 + UIKit 绘制）",
                "all": [
                    "struct AweRainbowCapsule: View",
                    "final class AweRainbowCapsuleView: UIView",
                ],
            },
            {
                "file": "Awe/Feed/RainbowStroke.swift",
                "label": "闭合 capsule 路径、上下两股起点 0 / 0.5、进度各占 0.5v",
                "all": [
                    "static func capsulePath(",
                    "for start in [CGFloat(0), CGFloat(0.5)]",
                    "let end = s.startFraction + 0.5 * v",
                    "isReduceMotionEnabled",
                    "a.duration = 8",
                ],
            },
            {
                "file": "Awe/Feed/GlassBar.swift",
                "label": "玻璃胶囊挂上外圈彩虹、支持拖动进度",
                "all": [
                    "AweRainbowCapsule(clock: model.pool.clock, scrub: scrub",
                ],
                "absent": ["BarFill"],
            },
        ],
        "fix": "补回 Awe/Feed/RainbowStroke.swift（可对照主线 DouDuo/DYConceptChrome.swift 的 DYRainbowCapsuleView），"
               "在 GlassBar 的 .overlay 里挂 AweRainbowCapsule(clock:scrub:active:)，并删掉原版白色进度填充 BarFill。",
    },
    {
        "no": 3,
        "title": "现在的倍速逻辑",
        "summary": "长按画面弹默认 8 档菜单；倍速按钮按自定义档位循环（减号分隔，存 douyin_custom_rate_v1）；两者共用 pool.rate。",
        "checks": [
            {
                "file": "Awe/Feed/PlaybackRates.swift",
                "label": "档位解析、自定义 key 与默认 8 档菜单",
                "all": [
                    "enum AwePlaybackRates",
                    'static let customKey = "douyin_custom_rate_v1"',
                    "re:static let presets:\\s*\\[Double\\]\\s*=\\s*\\[\\s*0\\.1,\\s*0\\.5,\\s*0\\.75,\\s*1(?:\\.0)?,\\s*1\\.25,\\s*1\\.5,\\s*2(?:\\.0)?,\\s*3(?:\\.0)?\\s*\\]",
                    "struct AweDefaultRateMenu: View",
                    "static func parseList(",
                    "static func next(",
                ],
            },
            {
                "file": "Awe/Feed/SpeedHold.swift",
                "label": "长按画面改为弹倍速菜单（不再 2× 加速）",
                "all": [
                    "struct SpeedHold: UIGestureRecognizerRepresentable",
                    "onMenu()",
                ],
            },
            {
                "file": "Awe/Feed/WatchScreen.swift",
                "label": "WatchScreen 接上 SpeedHold 与默认倍速菜单",
                "all": [
                    "SpeedHold(pool: model.pool, onMenu: { showsRateMenu = true })",
                    "AweDefaultRateMenu(current: model.pool.rate",
                ],
            },
            {
                "file": "Awe/Feed/GlassBar.swift",
                "label": "倍速按钮按自定义档位循环",
                "all": ["AwePlaybackRates.next(Double(model.pool.rate))"],
            },
            {
                "file": "Awe/Profile/SettingsScreen.swift",
                "label": "设置页可编辑并保存自定义倍速",
                "all": [
                    "AwePlaybackRates.save(rateInput, current: 1)",
                    "保存自定义倍速",
                ],
            },
        ],
        "fix": "补回 Awe/Feed/PlaybackRates.swift（AwePlaybackRates + AweDefaultRateMenu）、SpeedHold.swift 的 onMenu 回调、"
               "WatchScreen 的 showsRateMenu 菜单、GlassBar 的 cycleRate 和设置页的倍速输入分组；不要恢复原版长按 2× / 轮盘。",
    },
    {
        "no": 4,
        "title": "视频竖屏比例三档",
        "summary": "设置可选 100% 竖屏 / 70% 竖屏 / 抖音推荐顺序；推荐流按比例穿插，比例凑不齐也放宽垫上，不能加载几条后滑不动。",
        "checks": [
            {
                "file": "Awe/Feed/PlaybackRates.swift",
                "label": "三档策略枚举与存储 key（douyin_portrait_mix_v1）",
                "all": [
                    "enum AwePortraitMix: Int, CaseIterable, Identifiable",
                    "case allPortrait = 2",
                    "case seventy = 1",
                    "case recommended = 0",
                    'static let storageKey = "douyin_portrait_mix_v1"',
                    "100% 竖屏视频",
                    "70% 竖屏视频",
                    "抖音推荐顺序",
                ],
            },
            {
                "file": "Awe/Feed/PortraitMix.swift",
                "label": "候选池按比例穿插，支持 relaxed 兜底与 remix",
                "all": [
                    "final class PortraitMixQueue",
                    "func take(_ n: Int, relaxed: Bool = false)",
                    "let idx = relaxed ? 0 : pending.firstIndex",
                    "func remix(",
                ],
            },
            {
                "file": "Awe/Feed/FeedModel.swift",
                "label": "推荐流接入候选池；loadMore 先用池里/放宽兜底，防断粮",
                "all": [
                    "let mix = PortraitMixQueue()",
                    "func loadMore() async",
                    "mix.take(10, relaxed: true)",
                    "mix.enqueue(fresh, limit: need)",
                    "func remixUpcoming()",
                ],
            },
            {
                "file": "Awe/Profile/SettingsScreen.swift",
                "label": "设置页三档 Picker，切换后重排后面的作品",
                "all": [
                    'Picker("竖屏视频比例", selection: $portraitMix)',
                    "AwePortraitMix.allCases",
                    "AwePortraitMix.current =",
                    "router.recommended.remixUpcoming()",
                ],
            },
        ],
        "fix": "补回 PlaybackRates.swift 里的 AwePortraitMix 三档（key 复用 douyin_portrait_mix_v1）、PortraitMix.swift 的候选池、"
               "FeedModel 里的 mix / remixUpcoming 与 loadMore 的 relaxed: true 兜底（v1.2.1 修过滑几条就卡住），以及设置页三档 Picker。",
    },
    {
        "no": 5,
        "title": "按钮栏的隐藏逻辑",
        "summary": "评论面板打开、写弹幕、拖进度、清屏、横屏全屏时右下角按钮隐藏且不接收触摸；顶部频道栏/全屏/搜索默认隐藏、与右侧工具条同步显隐"
                   "（点工具按钮展开工具条才显示）；文字/底部玻璃条按条件隐藏或淡出；主流消息和下载在工具条里，右下角只留工具按钮。",
        "checks": [
            {
                "file": "Awe/Feed/WatchScreen.swift",
                "label": "按钮显示条件、顶部栏随工具条显隐、文字/频道栏隐藏、底部胶囊淡出",
                "all": [
                    "isShown: sheetHeight <= 40 && !writes && scrub == nil",
                    ".opacity(sheetHeight > 40 || isSwiping ? 0 : 1)",
                    "let hidesText = isClean ||",
                    "docks || scrub != nil || writes || post.live != nil",
                    "let showsChannels = isMain && fold == nil && rail == 0 && geo.size.height > geo.size.width && !isClean && !showsPanel && !writes",
                    "let showsTopBar = showsChannels && (showsTools || isToolsUp) && scrub == nil",
                    ".opacity(showsTopBar ? 1 : 0)",
                    ".allowsHitTesting(showsTopBar)",
                    "topGap: showsTopBar ? 50 : 0",
                ],
            },
            {
                "file": "Awe/Feed/WatchScreen.swift",
                "label": "主流右下角只留单颗工具按钮（消息已进工具条）",
                "all": [
                    "let corner = isMain ? CornerButtons.single : CornerButtons.size",
                    'isMain ? nil : "返回"',
                ],
            },
            {
                "file": "Awe/Feed/CornerButtons.swift",
                "label": "隐藏时不接收触摸、支持可选第二颗按钮",
                "all": [
                    "var isShown = true",
                    "var title: String?",
                    "press.corner = isShown ? frame : nil",
                    ".opacity(isShown ? 1 : 0)",
                ],
            },
            {
                "file": "Awe/Feed/WatchTools.swift",
                "label": "工具条含消息未读数和下载按钮",
                "all": [
                    'ToolItem(title: "消息", symbol: "bubble", badge: router.allUnread',
                    'ToolItem(title: "下载", symbol: "square.and.arrow.down"',
                ],
            },
            {
                "file": "Awe/Shared/ToolStrip.swift",
                "label": "工具条支持未读数字角标",
                "all": ["var badge = 0", "if item.badge > 0"],
            },
        ],
        "fix": "补回 WatchScreen 的 isShown 条件、showsTopBar 顶部栏与工具条同步显隐、hidesText / showsChannels / 底部 .opacity 淡出逻辑，CornerButtons 的 isShown 与 press.corner 置空，"
               "以及 WatchTools 的消息/下载入口和 ToolStrip 的 badge 支持。参考 AWE_MUST_HAVE.md 第 5 项。",
    },
    {
        "no": 6,
        "title": "静音逻辑（打开时默认静音）",
        "summary": "设置项「打开时默认静音」存 douyin_launch_muted_v1；启动即静音，音频会话 mixWithOthers 不打断别的 App 音乐；"
                   "按音量键解除静音；工具条可切静音；点播/直播播放器同步。",
        "checks": [
            {
                "file": "Packages/AweCore/Sources/AweCore/Media/AweMute.swift",
                "label": "AweMute 核心：启动静音、混音会话、音量键解除（含路由 0.6s 防误判）",
                "all": [
                    "public enum AweMute",
                    "douyin_launch_muted_v1",
                    "douyin_muted_v1",
                    "mixWithOthers",
                    "if d.bool(forKey: launchKey) { d.set(true, forKey: mutedKey) }",
                    "private static func watchVolumeKeys()",
                    "AVAudioSession.routeChangeNotification",
                    "> 0.6 else { return }",
                ],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Media/AudioSession.swift",
                "label": "音频会话按静音状态选择是否混音",
                "all": ["AweMute.sessionOptions"],
            },
            {
                "file": "Awe/AweApp.swift",
                "label": "启动时应用默认静音",
                "all": ["AweMute.apply()"],
            },
            {
                "file": "Awe/Profile/SettingsScreen.swift",
                "label": "设置页「打开时默认静音」开关",
                "all": [
                    "@AppStorage(AweMute.launchKey)",
                    'Toggle("打开时默认静音"',
                ],
            },
            {
                "file": "Awe/Feed/WatchTools.swift",
                "label": "工具条静音/取消静音按钮",
                "all": ["AweMute.setMuted(next)", "AweMute.isMuted"],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/PlayerPool.swift",
                "label": "点播播放器跟随静音状态切换",
                "all": [
                    "AweMute.apply()",
                    "s.player.isMuted = muted",
                    "p.isMuted = AweMute.isMuted",
                    "UserDefaults.didChangeNotification",
                    "live.setMuted(muted)",
                ],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/LivePlayer.swift",
                "label": "直播开始前同步静音状态",
                "all": ["engine.setMuted(AweMute.isMuted)"],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Media/DYLiveFLV.swift",
                "label": "直播静音渲染开关",
                "all": ["func setMuted(", "audio.isMuted = on"],
            },
        ],
        "fix": "补回 AweMute.swift、AudioSession 的 options、AweApp 启动调用、设置页开关、WatchTools 静音按钮、"
               "PlayerPool 静音同步与 LivePlayer/DYLiveFLV 的 setMuted；key 保持 douyin_launch_muted_v1 / douyin_muted_v1 与主线一致。",
    },
    {
        "no": 7,
        "title": "推荐里插入直播间开关",
        "summary": "设置里有「推荐里插入直播间」开关（key douyin_feed_live_v1，与主线一致，默认开启）；打开推荐流混入直播卡，"
                   "关闭则推荐只出短视频，关闭时立即移除当前条后面的直播并清候选池，打开时补直播卡到当前条后面。",
        "checks": [
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/FeedLive.swift",
                "label": "AweFeedLive 开关与主线同 key、默认开启",
                "all": [
                    "public enum AweFeedLive",
                    'public static let key = "douyin_feed_live_v1"',
                    "?? true",
                ],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/AweClient.swift",
                "label": "推荐拉取按开关保留或过滤直播卡",
                "all": [
                    "let liveOn = AweFeedLive.isEnabled",
                    "liveOn || $0.live == nil",
                ],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Bridge/DouyinBridge.swift",
                "label": "tab/feed 保留 cell_room 直播卡解析",
                "all": ["const mapLiveCard =", "a.cell_room"],
            },
            {
                "file": "Awe/Profile/SettingsScreen.swift",
                "label": "设置页有「推荐里插入直播间」开关并即时生效",
                "all": [
                    "@AppStorage(AweFeedLive.key) private var feedLive = true",
                    'Toggle("推荐里插入直播间", isOn: $feedLive)',
                    "router.recommended.applyLivePreference()",
                ],
            },
            {
                "file": "Awe/Feed/FeedModel.swift",
                "label": "开关切换立即作用于列表与候选池",
                "all": [
                    "func applyLivePreference()",
                    "mix?.removeLives()",
                    "func insertLivesAhead()",
                ],
            },
            {
                "file": "Awe/Feed/PortraitMix.swift",
                "label": "候选池支持清掉直播卡",
                "all": [
                    "func removeLives()",
                    "pending.removeAll { $0.live != nil }",
                ],
            },
        ],
        "fix": "补回 FeedLive.swift（AweFeedLive，key douyin_feed_live_v1 默认 true）、AweClient.recommended 的 liveOn 过滤、"
               "设置页「推荐里插入直播间」Toggle 与 onChange、FeedModel.applyLivePreference / insertLivesAhead、PortraitMixQueue.removeLives，"
               "并确认 DouyinBridge tabFeedJS 里的 mapLiveCard（cell_room 解析）没被上游删掉。参考 AWE_MUST_HAVE.md 第 7 项。",
    },

    {
        "no": 8,
        "title": "推荐视频时效与去重放宽",
        "summary": "设置里有「推荐视频时效」（不限 / 3 / 7 / 30 / 90 天，key douyin_feed_max_age_days_v1，默认不限）；"
                   "选了天数后推荐只取该天数内发布的新视频，直播与无发布时间的作品不受影响；凑不齐时优先没看过、按发布时间从新到旧，"
                   "最后才放看过的，Seen 保留最近 5000 条；切换时效立即移除当前条后面的过期作品并补足。",
        "checks": [
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/FeedFreshness.swift",
                "label": "AweFeedFreshness 时效选项、key 与判定",
                "all": [
                    "public enum AweFeedFreshness",
                    'public static let key = "douyin_feed_max_age_days_v1"',
                    "public static let options = [0, 3, 7, 30, 90]",
                    "public static func isFresh(",
                ],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/AweClient.swift",
                "label": "推荐拉取按时效多批凑数并兜底最新一批",
                "all": [
                    "AweFeedFreshness.maxAge == nil ? 3 : 8",
                    "AweFeedFreshness.isFresh(p)",
                    "bestBatch.sorted",
                ],
            },
            {
                "file": "Awe/Profile/SettingsScreen.swift",
                "label": "设置页有时效选择并即时生效",
                "all": [
                    "@AppStorage(AweFeedFreshness.key) private var feedDays = 0",
                    'Picker("推荐视频时效"',
                    "router.recommended.applyFreshnessPreference()",
                ],
            },
            {
                "file": "Awe/Feed/FeedModel.swift",
                "label": "放宽时优先未看过且按发布时间排序，切换时效即时清理",
                "all": [
                    "func applyFreshnessPreference()",
                    "AweFeedFreshness.isFresh($0)",
                    "backlog + last",
                ],
            },
            {
                "file": "Awe/Feed/PortraitMix.swift",
                "label": "候选池支持清掉过期作品",
                "all": [
                    "func removeStale()",
                    "pending.removeAll { !AweFeedFreshness.isFresh($0) }",
                ],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/Resume.swift",
                "label": "Seen 上限提高到 5000 减少重复",
                "all": ["private static let limit = 5000"],
            },
        ],
        "fix": "补回 FeedFreshness.swift（AweFeedFreshness，key douyin_feed_max_age_days_v1，默认不限）、AweClient.recommended 的时效过滤与最新一批兜底、"
               "设置页「推荐视频时效」Picker（含 onChange 调 applyFreshnessPreference）、FeedModel.applyFreshnessPreference 与 backlog 优先未看过/按发布时间排序、"
               "PortraitMixQueue.removeStale，并把 Seen.limit 提到 5000；确认 DouyinBridge.mapA 仍解析 create_time → publishedAt。参考 AWE_MUST_HAVE.md 第 8 项。",
    },

    {
        "no": 9,
        "title": "首屏加载优化",
        "summary": "启动时后台预热游客 cookie（DYGuest.ensure）；推荐流并行预拉多批、首批够 4 条先出画面；推荐界面不预载其它频道，进入对应频道才加载；"
                   "后台任务延后 3 秒；本地缓存放宽到 24 小时 / 8 条，冷启动先显示缓存再后台刷新。",
        "checks": [
            {
                "file": "Awe/AweApp.swift",
                "label": "启动后台预热游客身份与后台任务延后",
                "all": [
                    "Task { @MainActor in AweClient.warmUpGuest() }",
                    "try? await Task.sleep(for: .seconds(3))",
                ],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/AweClient.swift",
                "label": "游客预热入口",
                "all": ["public static func warmUpGuest()"],
            },
            {
                "file": "Awe/Feed/FeedModel.swift",
                "label": "推荐并行预拉与缓存 8 条",
                "all": [
                    "withTaskGroup(of: (Int, [Post]).self)",
                    "if round > 0, out.count >= 4",
                    ".prefix(8)",
                ],
            },
            {
                "file": "Awe/Feed/WatchScreen.swift",
                "label": "只有进入对应频道才拉数据",
                "all": [
                    ".task(id: router.stream == s)",
                    "guard router.stream == s else { return }",
                ],
            },
            {
                "file": "Awe/Wall/WallScreen.swift",
                "label": "卡片墙只在进入对应频道时加载",
                "all": [
                    ".task(id: isCurrent) { guard isCurrent else { return }; await model.loadIfNeeded() }",
                    "guard old != nil, router.stream == .nearby else { return }",
                ],
            },
            {
                "file": "Packages/AweCore/Sources/AweCore/Public/Resume.swift",
                "label": "缓存有效期放宽到 24 小时",
                "all": ["Date.now.timeIntervalSince(at) < 86400"],
            },
        ],
        "fix": "补回 AweApp.init 的 AweClient.warmUpGuest() 与后台任务 3 秒延后、AweClient.warmUpGuest、FeedModel.recommended 的 withTaskGroup 并行预拉与首批够 4 条先出画面、"
               "WatchScreen.pages 与 WallScreen 的按频道加载、FeedModel.settled 缓存 8 条、PostStore.load 的 86400 秒有效期。参考 AWE_MUST_HAVE.md 第 9 项。",
    },

]


def _norm(text: str) -> str:
    return _WS.sub(" ", text)


def _matched(text: str, pattern: str) -> bool:
    if pattern.startswith("re:"):
        return re.search(pattern[3:], text) is not None
    return _norm(pattern) in text


def _show(pattern: str) -> str:
    return pattern[3:] if pattern.startswith("re:") else pattern


def run_checks(root: Path) -> list[dict]:
    results = []
    for item in ITEMS:
        checks = []
        for check in item["checks"]:
            path = root / check["file"]
            problems = []
            if not path.is_file():
                problems.append("文件不存在")
            else:
                text = path.read_text(encoding="utf-8", errors="replace")
                for pat in check.get("all", []):
                    if not _matched(text, pat):
                        problems.append(f"缺少：{_show(pat)}")
                for pat in check.get("absent", []):
                    if _matched(text, pat):
                        problems.append(f"不应再出现：{_show(pat)}")
            checks.append({"label": check["label"], "file": check["file"], "ok": not problems, "problems": problems})
        results.append({"item": item, "ok": all(c["ok"] for c in checks), "checks": checks})
    return results


def print_report(results: list[dict], root: Path, quiet: bool) -> int:
    passed = sum(1 for r in results if r["ok"])
    total = len(results)
    failed = [r for r in results if not r["ok"]]

    if quiet:
        if not failed:
            print(f"[Awe 同步检查] {passed}/{total} 项必补功能通过 ✅")
            return 0
        print(f"[Awe 同步检查] {passed}/{total} 项通过，{total - passed} 项缺失 ❌")
        for r in failed:
            item = r["item"]
            print(f"  ❌ 第 {item['no']} 项：{item['title']}")
            for c in r["checks"]:
                if c["ok"]:
                    continue
                print(f"       - {c['file']}（{c['label']}）")
                for p in c["problems"]:
                    print(f"           · {p}")
            print(f"       补法：{item['fix']}")
        print(f"  完整清单：{REPORT}；补齐后重跑：python3 scripts/awe-sync-check.py")
        return 1

    print(f"Awe 上游同步必补功能检查（{len(ITEMS)} 项）")
    print(f"仓库：{root}")
    print("─" * 66)
    for r in results:
        item = r["item"]
        mark = "✅" if r["ok"] else "❌"
        print(f"[{item['no']}/{total}] {mark} {item['title']}")
        if not r["ok"]:
            print(f"     目标：{item['summary']}")
        for c in r["checks"]:
            cmark = "✅" if c["ok"] else "❌"
            print(f"     {cmark} {c['label']}  ({c['file']})")
            for p in c["problems"]:
                print(f"          · {p}")
        if not r["ok"]:
            print(f"     ↳ 补法：{item['fix']}")
        print()
    print("─" * 66)
    if not failed:
        print(f"结果：{passed}/{total} 项全部通过 ✅  可以继续构建/发布。")
        return 0
    print(f"结果：{passed}/{total} 项通过，{total - passed} 项缺失 ❌")
    print(f"请按 {REPORT} 逐项补回后，再运行 python3 scripts/awe-sync-check.py（需 {total}/{total} 通过）。")
    return 1


def main() -> int:
    ap = argparse.ArgumentParser(description="检查 Awe 同步上游后必补功能是否还在")
    ap.add_argument("--quiet", action="store_true", help="只输出缺失项（git 钩子用）")
    ap.add_argument("--root", default=str(HERE), help="要检查的仓库目录（默认当前仓库）")
    args = ap.parse_args()
    root = Path(args.root).resolve()
    return print_report(run_checks(root), root, args.quiet)


if __name__ == "__main__":
    raise SystemExit(main())
