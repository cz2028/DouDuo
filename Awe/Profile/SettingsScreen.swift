// SPDX-License-Identifier: GPL-3.0-only
import AweCore
import SwiftUI

struct SettingsScreen: View {
    @Environment(AweClient.self) private var client
    @Environment(Router.self) private var router
    @State private var wifi = QualityPreference[cellular: false]
    @State private var cellular = QualityPreference[cellular: true]
    @State private var portraitMix = AwePortraitMix.current.rawValue
    @State private var rateInput = AwePlaybackRates.savedText()
    @State private var cache: Int?
    @AppStorage(Appearance.key) private var appearance = 0
    @AppStorage("play.autonext") private var autoNext = false
    @AppStorage(AweMute.launchKey) private var launchMuted = false
    @AppStorage(AweFeedLive.key) private var feedLive = true
    @AppStorage(AweFeedFreshness.key) private var feedDays = 0

    var body: some View {
        Form {
            Group {
                Section {
                    Picker("外观", selection: $appearance) { ForEach(Appearance.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) } }
                    NavigationLink("频道") { StreamSettings().page(.grouped) }
                    Toggle("自动连播", isOn: $autoNext).tint(.green)
                    Toggle("隐藏消息未读角标", isOn: Bindable(router).hidesBadge).tint(.green)
                }
                Section {
                    Toggle("打开时默认静音", isOn: $launchMuted).tint(.green)
                } footer: {
                    Text("每次打开 App 时默认静音播放，不打断正在播放的音乐；按音量键可解除静音。")
                }
                Section {
                    Toggle("推荐里插入直播间", isOn: $feedLive).tint(.green)
                        .onChange(of: feedLive) { _, _ in router.recommended.applyLivePreference() }
                } footer: {
                    Text("打开后推荐里会混入正在直播的房间，点进去可看直播间；关闭后推荐只刷短视频。")
                }
                Section {
                    Picker("推荐视频时效", selection: $feedDays) {
                        ForEach(AweFeedFreshness.options, id: \.self) { d in
                            Text(d == 0 ? "不限" : "\(d) 天内").tag(d)
                        }
                    }
                    .onChange(of: feedDays) { _, _ in router.recommended.applyFreshnessPreference() }
                } footer: {
                    Text("只看所选天数内发布的推荐视频；「不限」按抖音推荐原样播放。直播和拿不到发布时间的作品不受影响。")
                }
                Section {
                    Picker("竖屏视频比例", selection: $portraitMix) {
                        ForEach(AwePortraitMix.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .onChange(of: portraitMix) { _, raw in
                        AwePortraitMix.current = AwePortraitMix(rawValue: raw) ?? .recommended
                        Resume.clear()
                        // 正在看的这条照常放，后面的按新比例重排
                        router.recommended.remixUpcoming()
                    }
                } footer: {
                    Text("竖屏时按所选比例均匀穿插竖屏与横屏视频；「抖音推荐顺序」按推荐原顺序播放。")
                }
                Section {
                    HStack {
                        Text("自定义档位")
                        Spacer(minLength: 8)
                        TextField("如 1-1.25-1.5-2", text: $rateInput)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 180)
                            .onSubmit(saveRate)
                    }
                    Button("保存自定义倍速", action: saveRate)
                        .disabled(rateInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("播放倍速")
                } footer: {
                    Text("倍速按钮按自定义档位循环，用减号 - 分隔（0.1~4.0）；长按播放画面弹出默认 8 档倍速菜单，最后点的优先。")
                }
                Section("清晰度") {
                    picker("Wi-Fi", $wifi) { QualityPreference[cellular: false] = $0 }
                    picker("蜂窝网络", $cellular) { QualityPreference[cellular: true] = $0 }
                }
                danmaku
                Section("存储") {
                    LabeledContent("缓存", value: cache.map { Int64($0).formatted(.byteCount(style: .file)) } ?? "–")
                    Button("清除缓存") {
                        Task {
                            await Task.detached { AweClient.clearCache() }.value
                            await measure()
                        }
                    }
                    .disabled((cache ?? 0) == 0)
                }
                Section {
                    Link(destination: URL(string: "https://github.com/huami1314/Awe/issues")!) {
                        HStack { Text("反馈"); Spacer(); Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
                    }
                    .foregroundStyle(.primary).accessibilityHint("在 GitHub 上打开")
                    ShareFileButton(title: "导出诊断日志") { try await Diagnostics.export() }
                }
                Section {
                    VersionRow()
                    UpdateRow()
                    NavigationLink("开源许可") { LicensesScreen().page() }
                }
                if client.session == .signedIn {
                    Section {
                        SignOutButton()
                    }
                }
            }
            .listRowBackground(Color.card)
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .task { await measure() }
        .onAppear { rateInput = AwePlaybackRates.savedText() }
    }

    private func saveRate() {
        _ = AwePlaybackRates.save(rateInput, current: 1)
        rateInput = AwePlaybackRates.savedText()
    }

    @ViewBuilder private var danmaku: some View {
        @Bindable var s = DanmakuSettings.shared
        Section {
            Toggle("弹幕", isOn: $s.isOn.animation(.smooth)).tint(.green)
            if s.isOn { DanmakuOptions() }
        }
    }

    private func picker(_ title: String, _ value: Binding<Quality>, _ save: @escaping (Quality) -> Void) -> some View {
        Picker(title, selection: value) { ForEach(QualityPreference.choices, id: \.self) { Text($0.title).tag($0) } }
            .onChange(of: value.wrappedValue) { _, q in save(q) }
    }

    private func measure() async { cache = await Task.detached { AweClient.cacheBytes() }.value }
}

struct LicensesScreen: View {
    private let texts = ["NOTICE", "LICENSE"].map { Bundle.main.url(forResource: $0, withExtension: nil).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "" }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) { ForEach(texts, id: \.self) { Text($0) } }
                .font(.footnote).frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle("开源许可")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 频道的顺序和开关
private struct StreamSettings: View {
    @Environment(Router.self) private var router
    var body: some View {
        @Bindable var order = StreamOrder.shared
        List {
            Section {
                ForEach($order.all, id: \.self, editActions: .move) { $s in
                    let isOn = order.shown.contains(s)
                    HStack(spacing: 14) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        Toggle(s == .nearby ? "同城" : s.title, isOn: Binding(get: { isOn }, set: { order.show(s, $0) })).tint(.green)
                    }
                        // 至少留一个
                        .disabled(isOn && order.shown.count == 1)
                }
            }
                .listRowBackground(Color.card)
        }
        .navigationTitle("频道")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: order.shown) { _, shown in if !shown.contains(router.stream) { router.stream = order.first } }
    }
}
