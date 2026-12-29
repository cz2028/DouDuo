// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public struct Author: Hashable, Sendable, Identifiable {
    public let name: String
    public let avatar: URL?
    let secUid: String?
    let uid: String?
    public let isFollowed: Bool
    public var id: String { secUid ?? uid ?? name }

    init(_ a: DYAweme.Author) {
        name = a.name
        avatar = a.avatar.flatMap(URL.init(string:))
        secUid = a.secUid?.isEmpty == false ? a.secUid : nil
        uid = a.uid?.isEmpty == false ? a.uid : nil
        isFollowed = (a.follow ?? 0) > 0
    }

    var raw: DYAweme.Author { .init(name: name, avatar: avatar?.absoluteString, secUid: secUid, uid: uid, follow: isFollowed ? 1 : 0) }
}

/// 一档清晰度。`auto` 按网络和设置挑，其余是这条视频真有的档位。
public enum Quality: Hashable, Sendable {
    case auto
    case lines(Int)

    public var title: String {
        switch self {
        case .auto: "自动"
        case .lines(2160): "4K"
        case .lines(1440): "2K"
        case .lines(let n): "\(n)p"
        }
    }
}

public struct Post: Identifiable, Hashable, Sendable {
    let raw: DYAweme

    init(_ raw: DYAweme) { self.raw = raw }

    #if DEBUG
    /// 测试用：直接放一个本地视频文件
    public static func file(_ url: URL, duration: Double) -> Post {
        // 文件名以 wide 开头的当横屏视频
        let isWide = url.lastPathComponent.hasPrefix("wide")
        return Post(DYAweme(id: "file-\(url.lastPathComponent)", desc: "测试文件", width: isWide ? 1280 : 360, height: isWide ? 720 : 640, duration: duration, play: url.absoluteString, cover: nil, images: [],
                     author: .init(name: "测试", avatar: nil, secUid: nil), stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "", isCollect: nil))
    }
    #endif

    public var id: String { raw.id }
    public var caption: String { raw.live?.title ?? raw.desc }
    /// 去掉话题标签的正文。一串 #话题 对看视频没有用，完整的在面板里
    public var words: String {
        var s = caption
        for tag in (raw.hashtagNames ?? []).sorted(by: { $0.count > $1.count }) { s = s.replacingOccurrences(of: "#" + tag, with: "") }
        s = s.replacingOccurrences(of: "#[^\\s#@]+", with: "", options: .regularExpression)
        return s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    public var author: Author { Author(raw.author) }
    /// 首帧，和视频同比例，接着播放时没有跳变
    public var cover: URL? { raw.cover.flatMap(URL.init(string:)) }
    /// 列表里用的封面：图集第一张、直播间封面，或作者选的那张
    public var poster: URL? { images.first ?? live?.cover ?? raw.poster.flatMap(URL.init(string:)) ?? cover }
    /// 宽 / 高。没有尺寸时按竖屏算
    public var aspect: Double { raw.videoAspect > 0 ? raw.videoAspect : 9.0 / 16 }
    public var duration: Double { raw.duration }
    public var images: [URL] { raw.images.compactMap(URL.init(string:)) }
    public var isGallery: Bool { !raw.images.isEmpty }
    /// 和 images 一一对应的实况短片，不是实况的那张是空
    public var clips: [URL?] {
        guard let v = raw.liveVideos, v.count == raw.images.count else { return images.map { _ in nil } }
        return v.map { $0.isEmpty ? nil : URL(string: $0) }
    }
    public var live: LiveRoom? { raw.live.map(LiveRoom.init) }
    public var likes: Int { raw.stats.digg }
    public var comments: Int { raw.stats.comment }
    public var collects: Int { raw.stats.collect }
    public var shares: Int { raw.stats.share }
    public var isLiked: Bool { (raw.userDigged ?? 0) > 0 }
    public var isCollected: Bool { (raw.isCollect ?? 0) > 0 }
    public var music: String { raw.music }
    /// 「3小时前发布 · 作者声明：内容由AI生成」这类说明
    public var note: String? { raw.metadataText() }
    /// 作者声明，比如「内容由AI生成」
    public var declaration: String? { raw.aiDeclaration.flatMap { $0.isEmpty ? nil : $0 } }
    public var published: Date? { raw.publishedAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } }
    public var webURL: URL { raw.live.map { URL(string: "https://live.douyin.com/\($0.webRid)")! } ?? raw.webURL }

    /// 这条视频真有的清晰度，从高到低
    public var qualities: [Quality] {
        Set((raw.gears ?? []).map(\.res)).sorted(by: >).map(Quality.lines)
    }

    public static func == (a: Post, b: Post) -> Bool { a.raw.id == b.raw.id }
    public func hash(into h: inout Hasher) { h.combine(raw.id) }
}

public struct Comment: Identifiable, Hashable, Sendable {
    public struct Picture: Hashable, Sendable {
        public let thumb: URL?
        public let full: URL?
        public let aspect: Double
    }

    public let id: String
    public let text: String
    public let author: Author
    public let likes: Int
    public let isLiked: Bool
    public let date: Date
    public let place: String?
    public let replyCount: Int
    public let replyToName: String?
    public let pictures: [Picture]

    init(_ c: DYComment) {
        id = c.id
        text = c.text
        author = Author(.init(name: c.name, avatar: c.avatar, secUid: c.sec, uid: c.uid))
        likes = c.digg
        isLiked = (c.userDigged ?? 0) > 0
        date = Date(timeIntervalSince1970: c.time)
        place = c.ip?.isEmpty == false ? c.ip : nil
        replyCount = c.replies
        replyToName = c.replyToName?.isEmpty == false ? c.replyToName : nil
        pictures = ((c.images ?? []) + [c.sticker].compactMap { $0 }).map {
            Picture(thumb: URL(string: $0.thumb), full: URL(string: $0.full), aspect: $0.w > 0 && $0.h > 0 ? $0.w / $0.h : 1)
        }
    }
}

public struct Profile: Hashable, Sendable {
    public let author: Author
    public let signature: String
    public let followers: Int
    public let following: Int
    public let likes: Int
    public let works: Int
    public let place: String?
    public let cover: URL?

    init(_ u: DYUser) {
        cover = u.cover.flatMap(URL.init(string:))
        author = Author(.init(name: u.name, avatar: u.avatar, secUid: u.secUid, uid: u.uid))
        signature = u.signature
        followers = u.followers
        following = u.following
        likes = u.likes
        works = u.works
        place = u.ip?.isEmpty == false ? u.ip : nil
    }
}

public struct LiveRoom: Identifiable, Hashable, Sendable {
    public let id: String
    public let webRid: String
    public let title: String
    public let owner: Author
    public let cover: URL?
    public let viewers: String
    public let isPortrait: Bool
    /// 可播线路，好的在前。空 = 要先 `AweClient.resolve` 一次
    public let streams: [URL]
    public var webURL: URL { URL(string: "https://live.douyin.com/\(webRid)") ?? URL(string: "https://live.douyin.com")! }

    init(_ r: DYLiveRoom) {
        id = r.id
        webRid = r.webRid
        title = r.title
        owner = Author(.init(name: r.owner, avatar: r.avatar, secUid: r.ownerSec, uid: r.ownerUID, follow: r.ownerFollow))
        cover = r.cover.flatMap(URL.init(string:))
        viewers = r.viewers
        isPortrait = r.portrait
        streams = r.liveStreams
    }

    init(_ l: DYAweme.FeedLive) {
        self.init(DYLiveRoom(id: l.roomID, webRid: l.webRid, title: l.title, owner: l.owner, avatar: l.avatar, cover: l.cover,
                             viewers: l.viewers, hls: l.hls, flv: l.flv, portrait: l.portrait, def: l.def,
                             ownerSec: l.ownerSec, ownerUID: l.ownerUID, ownerFollow: l.ownerFollow))
    }
}

/// 热榜的几个分榜
public enum HotBoard: String, CaseIterable, Identifiable, Sendable {
    case hot = "抖音热榜", fun = "娱乐榜", society = "社会榜", seeding = "种草榜", challenge = "挑战榜"
    public var id: String { rawValue }
    var query: (type: String, sub: String) {
        switch self {
        case .hot: ("0", "")
        case .fun: ("2", "2")
        case .society: ("2", "4")
        case .seeding: ("2", "seeding")
        case .challenge: ("2", "hotspot_challenge")
        }
    }
}

public struct HotTopic: Identifiable, Hashable, Sendable {
    public let title: String
    /// 置顶的那条没有名次
    public let rank: Int?
    public let heat: Int
    /// 「热」「新」「热议」这些标签的图
    public let label: URL?
    let sentence: String
    public var id: String { title }
}

/// 猜你想搜
public struct Guess: Identifiable, Hashable, Sendable {
    public let word: String
    public let isHot: Bool
    public var id: String { word }
}

public struct Page<Item: Sendable>: Sendable {
    public let items: [Item]
    public let next: String?

    init(_ items: [Item], _ cursor: String, _ more: Bool) {
        self.items = items
        next = more ? cursor : nil
    }
}

/// 互动通知：赞、评论、@、新粉丝、系统
public struct Notice: Identifiable, Hashable, Sendable {
    public enum Group: String, CaseIterable, Sendable {
        case all, comments, likes, mentions, fans
        public var title: String {
            switch self {
            case .all: "全部"
            case .comments: "评论"
            case .likes: "赞"
            case .mentions: "提到我"
            case .fans: "粉丝"
            }
        }
        var number: Int {
            switch self {
            case .all: 700
            case .comments: 2
            case .likes: 3
            case .mentions: 6
            case .fans: 401
            }
        }
    }

    public let id: String
    public let name: String
    public let avatar: URL?
    public let action: String
    public let detail: String
    public let quote: String?
    public let cover: URL?
    public let date: Date
    public let author: Author?
    public let postID: String?
    public let isUnread: Bool

    init(_ n: DYNotice) {
        id = n.id
        name = n.name
        avatar = n.avatar.flatMap(URL.init(string:))
        action = n.action
        detail = n.detail
        quote = n.quote
        cover = n.cover.flatMap(URL.init(string:))
        date = Date(timeIntervalSince1970: n.time)
        author = n.author.map(Author.init)
        postID = n.awemeID
        isUnread = !n.hasRead
    }
}

public enum Library: String, CaseIterable, Hashable, Sendable {
    case posts, likes, collects, history
    public var title: String {
        switch self {
        case .posts: "作品"
        case .likes: "喜欢"
        case .collects: "收藏"
        case .history: "历史"
        }
    }
    var kind: DYListKind {
        switch self {
        case .posts: .post
        case .likes: .like
        case .collects: .collect
        case .history: .history
        }
    }
}

public enum AweError: LocalizedError {
    case needsLogin
    case failed(String)
    public var errorDescription: String? {
        switch self {
        case .needsLogin: "请先登录抖音"
        case .failed(let m): m
        }
    }

    static func from(_ e: Error) -> AweError {
        if let e = e as? AweError { return e }
        let m = e.localizedDescription
        if m.contains("未登录") || m.contains("请先登录") { return .needsLogin }
        if case DYError.blocked = e { return .failed("加载失败，请稍后重试") }
        return .failed(m)
    }
}
