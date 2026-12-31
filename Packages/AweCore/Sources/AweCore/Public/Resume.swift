// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// 看过的作品，推荐里不再出现。只存在本机，留最近五千条
@MainActor
public enum Seen {
    private static let file = URL.applicationSupportDirectory.appending(path: "seen.json")
    private static let queue = DispatchQueue(label: "awe.seen", qos: .utility)
    private static let limit = 5000
    private static var order: [String] = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    private static var ids = Set(order)

    public static func contains(_ post: Post) -> Bool { ids.contains(post.id) }

    public static func add(_ post: Post) {
        guard post.live == nil, ids.insert(post.id).inserted else { return }
        order.append(post.id)
        // 攒一批再裁，不用每条都重建
        if order.count > limit + 200 { order.removeFirst(order.count - limit); ids = Set(order) }
        let all = order
        queue.async {
            try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
            try? JSONEncoder().encode(all).write(to: file, options: .atomic)
        }
    }
}

/// 一批作品存在本机，下次打开先放上，不用对着转圈等
public struct PostStore: Sendable {
    /// 推荐流里排在后面、还没看到的几条。看过的绝不存，不然每次打开都是同一条
    static let next = PostStore("next.json")
    /// 搜索页的「猜你想看」
    public static let notes = PostStore("notes.json")

    private let file: URL
    private static let queue = DispatchQueue(label: "awe.posts", qos: .utility)
    private init(_ name: String) { file = .cachesDirectory.appending(path: name) }

    public func save(_ posts: [Post]) {
        let raw = posts.filter { $0.live == nil }.map(\.raw), file = file
        Self.queue.async {
            // 没有可存的也要删掉旧的
            guard !raw.isEmpty, let d = try? JSONEncoder().encode(raw) else { try? FileManager.default.removeItem(at: file); return }
            try? d.write(to: file, options: .atomic)
        }
    }

    /// 超过一天的不用：内容旧了，图片和播放地址也会过期；一天内先顶上再后台换新
    public func load() -> [Post] {
        guard let at = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              Date.now.timeIntervalSince(at) < 86400, let d = try? Data(contentsOf: file),
              let raw = try? JSONDecoder().decode([DYAweme].self, from: d) else { return [] }
        return raw.map(Post.init)
    }

    func clear() { let file = file; Self.queue.async { try? FileManager.default.removeItem(at: file) } }
}

public enum Resume {
    public static func save(_ posts: [Post]) { PostStore.next.save(posts) }
    @MainActor public static func load() -> [Post] { PostStore.next.load().filter { !Seen.contains($0) } }
    /// 换账号时清掉，免得看到上一个账号的推荐
    public static func clear() { PostStore.next.clear() }
}
