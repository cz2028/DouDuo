// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// 播放倍速档位与自定义解析，规则与主线一致：
/// 输入框填一串倍速，用减号 - 分隔（也能输入小数），倍速按钮只在这些值之间循环；
/// 播放画面长按弹出的默认菜单则是固定的 8 档，两者最后点哪个以哪个为准。
enum AwePlaybackRates {
    static let customKey = "douyin_custom_rate_v1"
    static let minRate = 0.1
    static let maxRate = 4.0
    static let `default` = 1.0
    /// 播放界面长按画面弹出的默认倍速菜单（独立于自定义按钮循环档）
    static let presets: [Double] = [0.1, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    static func title(_ r: Double) -> String { r == 1 ? "1" : String(format: "%g", r) }

    /// 解析单个倍速；兼容中文输入法小数点。无效返回 nil。
    static func parse(_ s: String) -> Double? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "倍", with: "")
        for mark in ["。", "．", "，", ",", "、"] { t = t.replacingOccurrences(of: mark, with: ".") }
        guard let v = Double(t), v.isFinite else { return nil }
        return min(maxRate, max(minRate, v))
    }

    /// 解析整串倍速列表：统一用减号 - 分隔（全角／长减号也算），去重、限幅、过滤非法值；
    /// 空或全非法时保底 [1]，保证按钮至少有一档可切。
    static func parseList(_ s: String) -> [Double] {
        let normalized = s.replacingOccurrences(of: "－", with: "-")
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")
        var out: [Double] = []
        for token in normalized.split(separator: "-") {
            guard let v = parse(String(token)) else { continue }
            if !out.contains(where: { abs($0 - v) < 0.001 }) { out.append(v) }
        }
        return out.isEmpty ? [`default`] : out
    }

    /// 输入框文字的规范写法：减号分隔，用于保存时回写。
    static func serialize(_ list: [Double]) -> String {
        (list.isEmpty ? [`default`] : list).map(title).joined(separator: "-")
    }

    static func savedText() -> String {
        let s = UserDefaults.standard.string(forKey: customKey) ?? ""
        return s.isEmpty ? "1" : s
    }

    /// 循环到下一档；当前值不在列表里时从第一档开始。
    static func next(_ current: Double, custom: String? = nil) -> Double {
        let arr = parseList(custom ?? savedText())
        guard let i = arr.firstIndex(where: { abs($0 - current) < 0.001 }) else { return arr[0] }
        return arr[(i + 1) % arr.count]
    }

    /// 保存输入框内容：规范回写并立即落盘，返回生效档位。
    @discardableResult
    static func save(_ input: String, current: Double) -> Double {
        let list = parseList(input)
        UserDefaults.standard.set(serialize(list), forKey: customKey)
        return list.contains(where: { abs($0 - current) < 0.001 }) ? current : list[0]
    }
}

/// 播放界面长按画面弹出的默认倍速菜单。选中后作用当前这条，
/// 与倍速按钮共用 pool.rate：最后点哪个就以哪个为准。
struct AweDefaultRateMenu: View {
    let current: Float
    let onSelect: (Float) -> Void
    let onDismiss: () -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture(perform: onDismiss)
            VStack(spacing: 14) {
                Text("播放倍速")
                    .font(.headline)
                    .foregroundStyle(.white)
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(AwePlaybackRates.presets, id: \.self) { r in
                        let active = abs(Double(current) - r) < 0.001
                        Button { onSelect(Float(r)) } label: {
                            VStack(spacing: 3) {
                                Text(AwePlaybackRates.title(r) + "×")
                                    .font(.headline.monospacedDigit())
                                if active {
                                    Image(systemName: "checkmark").font(.caption2.bold())
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .foregroundStyle(.white)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14)
                                    .stroke(Color.white.opacity(active ? 0.85 : 0.15),
                                            lineWidth: active ? 1.5 : 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text("点空白处关闭")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(18)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            .padding(.horizontal, 36)
        }
        .accessibilityIdentifier("awe.defaultRateMenu")
    }
}

/// 竖屏时的竖屏视频占比策略，与主线一致。
/// rawValue 沿用主线键 `douyin_portrait_mix_v1`（0 = 推荐顺序，1 = 70% 竖屏，2 = 100% 竖屏）。
enum AwePortraitMix: Int, CaseIterable, Identifiable {
    case allPortrait = 2
    case seventy = 1
    case recommended = 0

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .allPortrait: return "100% 竖屏视频"
        case .seventy: return "70% 竖屏视频"
        case .recommended: return "抖音推荐顺序"
        }
    }

    /// nil = 按推荐原顺序；否则为竖屏穿插目标占比
    var targetRatio: Double? {
        switch self {
        case .allPortrait: return 1
        case .seventy: return 0.7
        case .recommended: return nil
        }
    }

    static let storageKey = "douyin_portrait_mix_v1"

    nonisolated static var current: AwePortraitMix {
        get { AwePortraitMix(rawValue: UserDefaults.standard.integer(forKey: storageKey)) ?? .recommended }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: storageKey) }
    }
}
