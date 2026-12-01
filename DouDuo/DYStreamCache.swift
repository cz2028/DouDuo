import AVFoundation
import Foundation
import Network

/// 边下边播（老板 2026-11-20 定 A 方案）。
///
/// 播放器永远只认一个地址 `ddstream://<id>`，数据全部由这里供：
/// 本地已有的字节直接从文件读，没有的现场从抖音 CDN 拉、一边喂给播放器一边写进同一个文件。
/// 播放器眼里只有一个连续的源，没有「本地 → 在线」的切换，所以不会再有以前那一下卡顿。
///
/// 省流量的关键是「允许下载到哪」（见 DYStreamPlan.horizon）：
/// - 还没划到的条只下开头几秒（秒开够用）；
/// - 正在看的条只比播放位置多下十几到三十秒；
/// - 划走就停，没看的部分一个字节都不下；看完的自然拼成完整文件，下次离线也能播。
enum DYStream {
    static let scheme = "ddstream"
    static let enabledKey = "douyin_stream_cache_v1"
    /// 设置里的「省流量模式」：用流量时降一档清晰度、只预热 1 条
    static let saverKey = "douyin_data_saver_v1"

    /// 设置里的「Wi-Fi 省流量」（老板 11-24 新增，默认关）：开 = Wi-Fi 下也只下开头；关 = 按预缓存数量整条下
    static let wifiSaverKey = "douyin_wifi_saver_v1"

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    /// 「蜂窝数据省流量」（沿用原「省流量模式」的键，默认开）
    static var saverOn: Bool { UserDefaults.standard.object(forKey: saverKey) as? Bool ?? true }
    static var wifiSaverOn: Bool { UserDefaults.standard.object(forKey: wifiSaverKey) as? Bool ?? false }
    /// 降一档清晰度 + 只预热下一条 + 不预连直播：只在「用流量且蜂窝省流量开」时
    static var saving: Bool { saverOn && DYNetPath.shared.cellular }

    static func url(for id: String) -> URL { URL(string: "\(scheme)://v/\(id)")! }
    static func id(of url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        let id = url.lastPathComponent
        return id.isEmpty ? nil : id
    }

    /// 给播放器的资源：本地整条有 → 本地文件；开着边下边播 → ddstream 资源；否则原样在线
    static func asset(for item: DYAweme, remote: URL) -> AVURLAsset {
        if remote.isFileURL { return AVURLAsset(url: remote) }
        if let local = DYVideoCache.localURL(item.id) { return AVURLAsset(url: local) }
        guard enabled else { return DYMedia.asset(remote) }
        let key = DYStreamStore.shared.register(item, remote: remote)
        let asset = AVURLAsset(url: url(for: key))
        asset.resourceLoader.setDelegate(DYStreamLoader.shared, queue: DYStreamLoader.queue)
        return asset
    }

    /// 只有 id 的地方（播放页）：已登记过就走 ddstream，否则原样
    static func asset(id: String, remote: URL) -> AVURLAsset {
        guard enabled, !remote.isFileURL, let item = DYStreamStore.shared.item(id) else {
            return remote.isFileURL ? AVURLAsset(url: remote) : DYMedia.asset(remote)
        }
        return asset(for: item, remote: remote)
    }
}

/// 流量策略（老板 11-24）：两个省流量开关 × 当前网络 → 清晰度 / 提前备几条 / 整条下几条
/// - Wi-Fi 省流量关（默认）：按「预缓存数量」提前备好，并把这几条整条下好
/// - Wi-Fi 省流量开：按「预缓存数量」提前备好，每条只下开头几秒，不播不继续下
/// - 蜂窝省流量开（默认）：低一档清晰度，只备下一条的开头
/// - 蜂窝省流量关：高清，提前备 2 条并整条下好
enum DYNetPolicy {
    struct Plan: Equatable {
        let lowQuality: Bool
        /// 提前建好播放器、取开头的条数
        let preload: Int
        /// 整条下载的条数（0 = 只取开头）
        let whole: Int
    }

    nonisolated static func plan(cellular: Bool, wifiSaver: Bool, cellSaver: Bool, streaming: Bool, limit: Int) -> Plan {
        let n = min(max(limit, 1), 10)
        // 预热播放器是最贵的常驻对象（每个都带 AVPlayer + 图层 + 解码会话）。
        // 缓存条数可以留 10，但同时活着的播放器最多 4 个，够覆盖滑动窗口且不再堆十几个。
        let players = min(n, 4)
        // 关了边下边播：没有「只下开头」这回事，按老办法整条下
        guard streaming else { return Plan(lowQuality: false, preload: players, whole: n) }
        if cellular {
            return cellSaver ? Plan(lowQuality: true, preload: 1, whole: 0) : Plan(lowQuality: false, preload: 2, whole: 2)
        }
        return Plan(lowQuality: false, preload: players, whole: wifiSaver ? 0 : n)
    }

    static var current: Plan {
        plan(cellular: DYNetPath.shared.cellular, wifiSaver: DYStream.wifiSaverOn, cellSaver: DYStream.saverOn,
             streaming: DYStream.enabled, limit: DYVideoCache.limit)
    }
}

/// 当前网络是不是蜂窝（流量）
final class DYNetPath: @unchecked Sendable {
    static let shared = DYNetPath()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var _cellular = false
    var cellular: Bool { lock.lock(); defer { lock.unlock() }; return _cellular }

    private init() {
        #if DEBUG
        // 真机测流量：DOUDUO_FORCE_CELLULAR=1 按「用流量」处理（Wi-Fi 下也走省流量路径）
        if ProcessInfo.processInfo.environment["DOUDUO_FORCE_CELLULAR"] == "1" { _cellular = true; return }
        #endif
        monitor.pathUpdateHandler = { [weak self] path in
            let cell = path.status == .satisfied && (path.isExpensive || path.usesInterfaceType(.cellular))
            self?.lock.lock(); self?._cellular = cell; self?.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "douduo.netpath"))
    }
}

// MARK: - 每条视频的稀疏缓存文件

/// 一条视频的边下边播状态：一个按偏移写的稀疏文件 + 已有区间 + 文件信息。
final class DYStreamEntry: @unchecked Sendable {
    /// 视频 id（播放位置、正式缓存都按它）
    let id: String
    /// 缓存文件名：省流量档单独一份（不同清晰度是不同文件，字节不能混）
    let key: String
    var item: DYAweme
    /// 候选地址（同一条视频）：第一个成功的锁定为 source，之后只认同样大小的文件
    var sources: [URL]
    var source: URL?
    /// 跳转后的最终 CDN 地址（省掉每次 0.15s 的重定向）；403 / 失败时清空重新走跳转
    var resolved: URL?
    var total: Int64?
    var contentType = "video/mp4"
    var ranges: [Range<Int64>] = []
    var mediaStart: Int64?
    /// 拖进度条 / 读尾部 moov 时临时放开的窗口
    var windows: [Range<Int64>] = []
    /// 本条已从网络拉了多少字节（这次运行）
    var fetched: Int64 = 0
    var lastUsed = Date()
    var adopted = false
    /// 当前条的后台补货是否在跑
    var pumping = false
    /// 正在下载中的区间：别的请求要这段就等它写进来，不重复下
    var inflight: [Range<Int64>] = []
    /// 第一次拿文件大小（多个请求同时来只发一次）
    var infoTask: Task<Void, Error>?
    let lock = NSLock()

    /// 开头这段是否已经下好、够起播。
    /// AVPlayerItem 要到 readyToPlay 才算「可翻页」，网络慢时要等好几秒；
    /// 但我们的边下边播头部通常早得多，头部到位就该放行（页面中央有加载提示兜底）。
    func hasHead(_ minBytes: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let base = mediaStart ?? 0
        return ranges.contains { r in
            r.lowerBound <= base + 4096 && r.upperBound - max(r.lowerBound, base) >= minBytes
        }
    }

    init(key: String, item: DYAweme, sources: [URL]) {
        id = item.id; self.key = key; self.item = item; self.sources = sources
    }

    var dataURL: URL { DYStreamStore.dir.appendingPathComponent("\(key).part") }
    var metaURL: URL { DYStreamStore.dir.appendingPathComponent("\(key).json") }

    struct Meta: Codable { var total: Int64; var contentType: String; var ranges: [[Int64]]; var mediaStart: Int64? }

    func loadMeta() {
        guard let d = try? Data(contentsOf: metaURL), let m = try? JSONDecoder().decode(Meta.self, from: d),
              FileManager.default.fileExists(atPath: dataURL.path) else { return }
        total = m.total; contentType = m.contentType; mediaStart = m.mediaStart
        ranges = m.ranges.compactMap { $0.count == 2 && $0[0] < $0[1] ? $0[0]..<$0[1] : nil }
    }

    func saveMeta() {
        guard let total else { return }
        let m = Meta(total: total, contentType: contentType, ranges: ranges.map { [$0.lowerBound, $0.upperBound] }, mediaStart: mediaStart)
        if let d = try? JSONEncoder().encode(m) { try? d.write(to: metaURL, options: .atomic) }
    }

    func read(_ offset: Int64, _ count: Int) -> Data? {
        guard count > 0, DYStreamPlan.contiguous(from: offset, in: ranges) >= Int64(count),
              let h = try? FileHandle(forReadingFrom: dataURL) else { return nil }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(offset))
        return try? h.read(upToCount: count)
    }

    func write(_ data: Data, at offset: Int64) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dataURL.path) { fm.createFile(atPath: dataURL.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: dataURL) else { return }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(offset))
        try? h.write(contentsOf: data)
        ranges = DYStreamPlan.insert(offset..<(offset + Int64(data.count)), into: ranges)
        fetched += Int64(data.count)
        if mediaStart == nil, let total {
            mediaStart = DYStreamPlan.mediaStart(total: total) { o, n in
                let have = DYStreamPlan.contiguous(from: o, in: ranges)
                return have >= 8 ? self.readRaw(o, Int(min(Int64(n), have))) : nil
            }
        }
    }

    private func readRaw(_ offset: Int64, _ count: Int) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: dataURL) else { return nil }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(offset))
        return try? h.read(upToCount: count)
    }

    var shape: DYStreamPlan.Shape? {
        guard let total else { return nil }
        return .init(total: total, mediaStart: mediaStart ?? 0, duration: item.duration)
    }

    var complete: Bool { total.map { DYStreamPlan.isComplete(ranges, total: $0) } ?? false }
}

/// 所有条目的登记处 + 播放位置（决定每条最多下到哪）
final class DYStreamStore: @unchecked Sendable {
    static let shared = DYStreamStore()
    static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("dd-videos", isDirectory: true).appendingPathComponent("stream", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    /// 部分缓存最多留多少条（按最近使用淘汰）
    static let keep = 30

    private let lock = NSLock()
    private var entries: [String: DYStreamEntry] = [:]
    private var items: [String: DYAweme] = [:]
    private var currentID: String?
    private var playhead: [String: Double] = [:]
    /// 当前条播放位置最后一次推进的时间：一直不动 = 还没起播 / 卡住等数据
    private var advancedAt = Date.distantPast
    /// 本次运行网络总下载量（日志对比用）
    private(set) var sessionBytes: Int64 = 0

    /// 登记一条并返回缓存 key。省流量模式（用流量时）优先用低一档的地址（抖音给的 H.265 档通常一半码率）
    @discardableResult
    func register(_ item: DYAweme, remote: URL) -> String {
        let saver = DYStream.saving ? item.playSaver.flatMap(URL.init(string:)) : nil
        let key = saver != nil ? item.id + "~s" : item.id
        var sources = [saver, remote, item.play.flatMap(URL.init(string:)), item.playAlt.flatMap(URL.init(string:))].compactMap { $0 }
        var seen = Set<URL>(); sources = sources.filter { seen.insert($0).inserted }
        lock.lock(); defer { lock.unlock() }
        items[item.id] = item
        if let e = entries[key] { e.item = item; e.sources = sources; e.lastUsed = Date(); return key }
        let e = DYStreamEntry(key: key, item: item, sources: sources)
        e.loadMeta()
        entries[key] = e
        return key
    }

    func item(_ id: String) -> DYAweme? { lock.lock(); defer { lock.unlock() }; return items[id] }

    func entry(_ key: String) -> DYStreamEntry? {
        lock.lock(); defer { lock.unlock() }
        let e = entries[key]; e?.lastUsed = Date(); return e
    }

    /// 播放器每 0.25s 报一次（只报当前条）
    func setPlayhead(_ id: String, _ seconds: Double) {
        lock.lock()
        let previous = currentID
        let moved = previous != id || abs((playhead[id] ?? -1) - seconds) > 0.05
        currentID = id; playhead[id] = seconds
        if moved { advancedAt = Date() }
        let leaving = previous != id ? entries.values.filter { $0.id == previous } : []
        lock.unlock()
        DYStreamLoader.shared.bump()
        logLeave(leaving)
        if previous != id, let e = entry(forVideo: id) { DYStreamLoader.shared.pump(e) }
        if previous != id { scheduleTrim() }
    }

    /// 页面一激活（划到这条）就算当前条——不能等时间观察者报播放位置：
    /// 还没起播时观察者不报，下载又只给当前条放开 → 互相等，长视频永远起不来（真机实测等 20 秒）
    func activate(_ id: String, at seconds: Double = 0) {
        lock.lock()
        let previous = currentID
        let changed = previous != id
        if changed { currentID = id; advancedAt = Date(); if playhead[id] == nil { playhead[id] = seconds } }
        let leaving = changed ? entries.values.filter { $0.id == previous } : []
        lock.unlock()
        if changed { DYStreamLoader.shared.bump(); scheduleTrim() }
        logLeave(leaving)
        if let e = entry(forVideo: id) { DYStreamLoader.shared.pump(e) }
    }

    private var trimScheduled = false
    /// 换条后 5 秒在后台清一次（同一时间只排一个）
    func scheduleTrim() {
        lock.lock(); let skip = trimScheduled; trimScheduled = true; lock.unlock()
        guard !skip else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.trimScheduled = false; self.lock.unlock()
            self.trim()
        }
    }

    /// 换条时记一笔：上一条实际下了多少 / 总共多大 / 看到第几秒——验证省了多少流量
    private func logLeave(_ list: [DYStreamEntry]) {
        for e in list {
            e.lock.lock(); let got = e.fetched, total = e.total ?? 0, have = DYStreamPlan.covered(e.ranges); e.lock.unlock()
            DYLiveModel.log("DDSTREAM leave \(e.id.suffix(6)) key=\(e.key == e.id ? "hd" : "saver") net=\(got / 1024)KB have=\(have / 1024)KB total=\(total / 1024)KB watched=\(Int(position(e.id) ?? 0))/\(Int(e.item.duration))s session=\(sessionBytes / 1024 / 1024)MB")
        }
    }

    /// 当前条且播放位置超过 1 秒没推进（还没起播 / 卡住等数据）：播放器要多少给多少，不卡着它
    func isStarving(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // 划到后先给 1.5 秒正常起播；过了还没动才算「饿」（模拟器实测：一划到就算饿，
        // 起播前播放器猛要数据，每条都多下 2–4MB，省流量只剩 16%）
        return currentID == id && Date().timeIntervalSince(advancedAt) > 1.5
    }

    /// 这条视频最近用的那份缓存（高清 / 省流量各一份时取最近用的）
    func entry(forVideo id: String) -> DYStreamEntry? {
        lock.lock(); defer { lock.unlock() }
        return entries.values.filter { $0.id == id }.max { $0.lastUsed < $1.lastUsed }
    }

    func isCurrent(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return currentID == id }

    /// 起播慢诊断（DDWAIT）：这条的边下边播状态——本地有哪些段、哪些在下、允许下到哪、是不是在「饿」
    func debugLine(forVideo id: String) -> String {
        guard let e = entry(forVideo: id) else { return "stream=none" }
        let horizon = self.horizon(e).map { "\($0 / 1024)KB" } ?? "-"
        let starving = isStarving(id)
        e.lock.lock(); defer { e.lock.unlock() }
        func kb(_ r: Range<Int64>) -> String { "\(r.lowerBound / 1024)-\(r.upperBound / 1024)" }
        let total = e.total.map { "\($0 / 1024)KB" } ?? "?"
        return "key=\(e.key == e.id ? "hd" : "saver") total=\(total) moovEnd=\(e.mediaStart.map { "\($0 / 1024)KB" } ?? "?") have=[\(e.ranges.map(kb).joined(separator: ","))] inflight=[\(e.inflight.map(kb).joined(separator: ","))] horizon=\(horizon) starving=\(starving) pumping=\(e.pumping) windows=\(e.windows.count)"
    }
    func position(_ id: String) -> Double? { lock.lock(); defer { lock.unlock() }; return playhead[id] }

    func noteFetched(_ n: Int64) { lock.lock(); sessionBytes += n; lock.unlock() }

    /// 这条现在最多允许下到哪个字节
    func horizon(_ e: DYStreamEntry) -> Int64? {
        e.lock.lock(); let shape = e.shape; e.lock.unlock()
        guard let shape else { return nil }
        return DYStreamPlan.horizon(shape: shape, playhead: position(e.id), current: isCurrent(e.id),
                                    cellular: DYNetPath.shared.cellular)
    }

    /// 下完整条：硬链接成正式缓存（DYVideoCache 的 <id>.mp4，不多占空间），之后直接本地播
    func finishIfComplete(_ e: DYStreamEntry) {
        e.lock.lock(); let done = e.complete && !e.adopted, total = e.total ?? 0
        if done { e.adopted = true }
        e.lock.unlock()
        guard done else { return }
        let item = e.item, src = e.dataURL
        Task { await DYVideoCache.shared.adoptStreamed(item, file: src, bytes: Int(total)) }
        DYLiveModel.log("DDSTREAM complete \(e.id.suffix(6)) \(total / 1024)KB")
    }

    /// 边下边播的半截文件最多占多少（超了按最近使用淘汰）
    static let keepBytes: Int64 = 300 * 1024 * 1024

    /// 清理边下边播目录（启动时 + 每次换条时）。以前这个函数没人调，半截文件一直堆着不删（老板 11-21：视频缓存 8.67GB）。
    /// 规则：已整条收进正式缓存的、孤儿文件直接删；其余按最近使用留 keep 条且不超过 keepBytes。
    /// 正在播 / 正在下 / 2 分钟内刚用过的不动。
    func trim() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileAllocatedSizeKey, .fileSizeKey]
        guard let files = try? fm.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: keys) else { return }
        lock.lock()
        let current = currentID
        let busy = Set(entries.values.filter { e in
            e.lock.lock(); defer { e.lock.unlock() }
            return !e.inflight.isEmpty || e.pumping || e.id == current
        }.map(\.key))
        lock.unlock()
        let names = Set(files.map(\.lastPathComponent))
        let now = Date()
        func mtime(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        func size(_ u: URL) -> Int64 {
            let v = try? u.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey])
            return Int64(v?.fileAllocatedSize ?? v?.fileSize ?? 0)
        }
        func untouchable(_ key: String, _ u: URL) -> Bool { busy.contains(key) || now.timeIntervalSince(mtime(u)) < 120 }
        var removed = 0, freed: Int64 = 0
        func drop(_ key: String) {
            let part = Self.dir.appendingPathComponent(key + ".part"), meta = Self.dir.appendingPathComponent(key + ".json")
            freed += size(part)
            try? fm.removeItem(at: part); try? fm.removeItem(at: meta)
            lock.lock(); entries[key] = nil; lock.unlock()
            removed += 1
        }
        // 孤儿 .json（没有对应 .part）
        for f in files where f.pathExtension == "json" && !names.contains(f.deletingPathExtension().lastPathComponent + ".part") {
            try? fm.removeItem(at: f)
        }
        var parts = files.filter { $0.pathExtension == "part" }
        // 已整条收进正式缓存（.part 只是它的硬链接，留着会在正式缓存删掉后继续占盘）、或没有 .json 的孤儿
        for f in parts {
            let key = f.deletingPathExtension().lastPathComponent
            let id = String(key.split(separator: "~").first ?? Substring(key))
            let orphan = !names.contains(key + ".json")
            if (DYVideoCache.localURL(id) != nil || orphan) && !untouchable(key, f) { drop(key) }
        }
        parts = parts.filter { fm.fileExists(atPath: $0.path) }.sorted { mtime($0) > mtime($1) }
        var kept = 0, keptBytes: Int64 = 0
        for f in parts {
            let key = f.deletingPathExtension().lastPathComponent
            let b = size(f)
            if untouchable(key, f) || (kept < Self.keep && keptBytes + b <= Self.keepBytes) {
                kept += 1; keptBytes += b
            } else {
                drop(key)
            }
        }
        // items/playhead 之前只写不删：刷得越多内存里堆的 DYAweme 越多（卡顿累积源之一）。
        // 与 entries 同步裁剪，只留还活着的 + 当前条，避免缓存字典无界增长。
        lock.lock()
        let liveIDs = Set(entries.values.map(\.id))
        let keepCurrent = current
        let beforeItems = items.count
        items = items.filter { id, _ in liveIDs.contains(id) || id == keepCurrent }
        playhead = playhead.filter { id, _ in liveIDs.contains(id) || id == keepCurrent }
        let afterItems = items.count
        lock.unlock()
        if removed > 0 || beforeItems != afterItems {
            DYLiveModel.log("DDSTREAM trim removed=\(removed) freed=\(freed / 1024 / 1024)MB kept=\(kept) keptMB=\(keptBytes / 1024 / 1024) items \(beforeItems)→\(afterItems)")
        }
    }

    /// 整条缓存已就位：删掉这条视频的半截文件（播放器那边下次读会走整条文件）
    func dropPartial(_ id: String) {
        lock.lock()
        let parts = entries.values.filter { $0.id == id && !$0.adopted }
        lock.unlock()
        lock.lock(); let current = currentID; lock.unlock()
        for e in parts {
            // 正在播 / 正在下 / 在补货的先不删（播放器可能还在读这份），换条后由 trim 收尾
            e.lock.lock(); let busy = !e.inflight.isEmpty || e.pumping || e.id == current; e.lock.unlock()
            if busy { continue }
            // 以前只删 .json、留着 .part：数据文件永远不删（缓存越堆越大的原因之一）
            try? FileManager.default.removeItem(at: e.metaURL)
            try? FileManager.default.removeItem(at: e.dataURL)
            lock.lock(); entries[e.key] = nil; lock.unlock()
        }
    }

    func clearAll() {
        lock.lock(); entries = [:]; lock.unlock()
        try? FileManager.default.removeItem(at: Self.dir)
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
    }
}

// MARK: - AVAssetResourceLoader

/// 播放器要数据 → 这里给。一个请求 = 一个 Task：本地有就读本地；没有就在允许范围内拉网络、边拉边喂。
/// 超出允许范围的请求挂起，等播放位置推进（setPlayhead → wake）再继续——这就是「看到哪下到哪」。
final class DYStreamLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let shared = DYStreamLoader()
    static let queue = DispatchQueue(label: "douduo.stream.loader")

    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForRequest = 20
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// 播放位置 / 当前条一变就 +1；挂起的请求看到变化就回去重新判断
    private var generation = 0

    /// CDN 连接预热：已握过手的 host（每个 host 一次，不重复浪费流量）。
    private var preconnected = Set<String>()
    private let preconnectLock = NSLock()

    func bump() { lock.lock(); generation &+= 1; lock.unlock() }
    private var gen: Int { lock.lock(); defer { lock.unlock() }; return generation }

    /// feed 到位后预热接下来几条视频的 CDN 连接（老板 12-01「连接层优化」）。
    ///
    /// 原理：每条视频的 play 地址是带签名的 CDN URL，不同视频常落在不同 host；
    /// 首次请求一个新 host 要 DNS + TCP + TLS 握手，4G 下 0.2–0.5s，用户划到那一刻才做就成了「慢」。
    /// 这里在还没划到之前就用 `Range: bytes=0-0` 只取 1 字节，提前把握手做完、连接留在池子里。
    ///
    /// 关键：**必须用 self.session** —— URLSession 的连接池是按 session 实例共享的，
    /// 换个 session 预热等于没做（连接进的是另一个池，起播请求还是得重新握手）。
    /// 每个 host 只预热一次，最多 4 条（蜂窝 2 条省流量），3 秒超时不占连接。
    func warmup(_ items: [DYAweme]) {
        let cap = DYNetPath.shared.cellular ? 2 : 4
        var seen = Set<String>()
        var targets: [URL] = []
        for a in items {
            guard let s = a.play ?? a.playFast, let u = URL(string: s), let host = u.host else { continue }
            guard seen.insert(host).inserted else { continue }
            targets.append(u)
            if targets.count >= cap { break }
        }
        for u in targets {
            let key = u.host ?? u.absoluteString
            preconnectLock.lock(); let fresh = preconnected.insert(key).inserted; preconnectLock.unlock()
            guard fresh else { continue }
            var r = URLRequest(url: u)
            r.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            r.timeoutInterval = 3
            DYMedia.headers.forEach { r.setValue($1, forHTTPHeaderField: $0) }
            let task = session.dataTask(with: r)
            task.delegate = DYPreconnectDelegate.shared
            task.resume()
        }
    }

    /// 超出允许范围的请求在这里等：播放位置推进 / 换条 / 超时 就回去重算
    private func park(seconds: Double) async throws {
        let start = gen
        let deadline = Date().addingTimeInterval(seconds)
        while gen == start, Date() < deadline {
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    /// 当前条的后台补货：不等播放器来要，自己把「播放位置之后 18–30 秒」提前下到本地。
    /// 播放器默认只在缓冲快见底时才来要数据，那时再联网就来不及，每次都卡 1–3 秒（模拟器实测）。
    /// 有了补货，播放器要的数据基本都已在本地，读本地是瞬间的。只有当前条在跑，划走自动停。
    func pump(_ e: DYStreamEntry) {
        e.lock.lock()
        if e.pumping { e.lock.unlock(); return }
        e.pumping = true
        e.lock.unlock()
        Task.detached(priority: .utility) { [weak self] in
            defer { e.lock.lock(); e.pumping = false; e.lock.unlock() }
            guard let self else { return }
            if DYVideoCache.localURL(e.id) != nil { return }
            do { try await self.ensureInfo(e) } catch { return }
            while DYStreamStore.shared.isCurrent(e.id), !Task.isCancelled, DYVideoCache.localURL(e.id) == nil {
                let horizon = DYStreamStore.shared.horizon(e) ?? 0
                let pos = DYStreamStore.shared.position(e.id) ?? 0
                e.lock.lock()
                guard let total = e.total, let shape = e.shape else { e.lock.unlock(); return }
                // 从播放位置往后找第一个缺口
                var need = shape.offset(at: pos)
                if pos < 1 { need = 0 }
                need += DYStreamPlan.contiguous(from: need, in: e.ranges)
                // 低水位补货：本地领先播放位置不到前瞻的一半就补，一次至少 512KB（可略超前瞻）。
                // 以前沿用播放器那套「攒够 512KB 才发」：码率低的视频要播十几秒才攒够，
                // 期间缓冲见底卡 2.4 秒（模拟器实测）。
                let playOffset = pos < 1 ? 0 : shape.offset(at: pos)
                let ahead = need - playOffset, window = max(horizon - playOffset, 1)
                var fetch: Range<Int64>? = nil
                if need < total, ahead < window / 2 || horizon - need >= DYStreamPlan.minFetchBytes {
                    var end = min(total, max(horizon, need + DYStreamPlan.minFetchBytes), need + DYStreamPlan.chunkBytes)
                    if let next = DYStreamPlan.nextCachedStart(after: need, in: e.ranges) { end = min(end, next) }
                    if end > need { fetch = need..<end }
                }
                if let f = fetch, e.inflight.contains(where: { $0.overlaps(f) }) { fetch = nil }
                if let f = fetch { e.inflight.append(f) }
                e.lock.unlock()
                guard let fetch else {
                    if need >= total { return }
                    try? await self.park(seconds: 2)
                    continue
                }
                do { try await self.download(e, fetch, sink: nil) } catch {
                    e.lock.lock(); e.inflight.removeAll { $0 == fetch }; e.lock.unlock()
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                e.lock.lock(); e.inflight.removeAll { $0 == fetch }; e.lock.unlock()
            }
        }
    }

    /// Wi-Fi 整条预下：往同一个边下边播文件里补齐缺口（不再另下一份完整文件，避免同一条下两遍）。
    /// 补齐后 finishIfComplete 会把它收成正式缓存。返回是否拼齐。
    func fillWhole(_ item: DYAweme, remote: URL) async -> Bool {
        let key = DYStreamStore.shared.register(item, remote: remote)
        guard let e = DYStreamStore.shared.entry(key) else { return false }
        do { try await ensureInfo(e) } catch { return false }
        while !Task.isCancelled {
            e.lock.lock()
            guard let total = e.total else { e.lock.unlock(); return false }
            if e.complete { e.lock.unlock(); return true }
            // 第一个缺口：0 没有就从 0，否则从第一段之后
            let need: Int64 = (e.ranges.first?.lowerBound ?? 1) > 0 ? 0 : (e.ranges.first?.upperBound ?? 0)
            var end = min(total, need + DYStreamPlan.chunkBytes)
            if let next = DYStreamPlan.nextCachedStart(after: need, in: e.ranges) { end = min(end, next) }
            let busy = e.inflight.contains { $0.contains(need) }
            let fetch = need..<end
            if !busy { e.inflight.append(fetch) }
            e.lock.unlock()
            if busy { try? await Task.sleep(for: .milliseconds(200)); continue }
            defer { e.lock.lock(); e.inflight.removeAll { $0 == fetch }; e.lock.unlock() }
            do { try await download(e, fetch, sink: nil) } catch { return false }
        }
        return false
    }

    /// 只把开头（预热范围：Wi-Fi 约 6 秒）下好。整条预下之前先跑这个，保证后面一两条划到就能起播。
    /// 11-24 真机：慢起播的 13 条里 9 条当时正在整条下别的视频，下一条的开头被挤得只剩 1 秒左右；
    /// 看直播时直播流也在抢网速，直播后面那条划到时常常只缓冲了 0.8–1 秒。
    func fillHead(_ item: DYAweme, remote: URL) async {
        let key = DYStreamStore.shared.register(item, remote: remote)
        guard let e = DYStreamStore.shared.entry(key) else { return }
        do { try await ensureInfo(e) } catch { return }
        while !Task.isCancelled {
            // horizon 自己要拿 e.lock（NSLock 不可重入），先在锁外算
            guard let horizon = DYStreamStore.shared.horizon(e) else { return }
            e.lock.lock()
            guard let total = e.total else { e.lock.unlock(); return }
            let limit = min(total, horizon)
            let need = DYStreamPlan.contiguous(from: 0, in: e.ranges)
            if need >= limit { e.lock.unlock(); return }
            var end = min(limit, need + DYStreamPlan.chunkBytes)
            if let next = DYStreamPlan.nextCachedStart(after: need, in: e.ranges) { end = min(end, next) }
            let fetch = need..<end
            let busy = e.inflight.contains { $0.overlaps(fetch) }
            if !busy { e.inflight.append(fetch) }
            e.lock.unlock()
            // 播放器（预热的那个）正在要这段：等它下完再看
            if busy { try? await Task.sleep(for: .milliseconds(150)); continue }
            defer { e.lock.lock(); e.inflight.removeAll { $0 == fetch }; e.lock.unlock() }
            do { try await download(e, fetch, sink: nil) } catch { return }
        }
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource req: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = req.request.url, let streamKey = DYStream.id(of: url), let e = DYStreamStore.shared.entry(streamKey) else { return false }
        let key = ObjectIdentifier(req)
        let t = Task { [weak self] in
            await self?.serve(req, entry: e)
            self?.lock.lock(); self?.tasks[key] = nil; self?.lock.unlock()
        }
        lock.lock(); tasks[key] = t; lock.unlock()
        return true
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel req: AVAssetResourceLoadingRequest) {
        lock.lock(); let t = tasks.removeValue(forKey: ObjectIdentifier(req)); lock.unlock()
        t?.cancel()
    }

    // MARK: 供数据

    private func serve(_ req: AVAssetResourceLoadingRequest, entry e: DYStreamEntry) async {
        do {
            try await ensureInfo(e)
            guard let total = e.total else { throw URLError(.badServerResponse) }
            if let info = req.contentInformationRequest {
                info.contentType = "public.mpeg-4"
                info.contentLength = total
                info.isByteRangeAccessSupported = true
            }
            guard let dr = req.dataRequest else { req.finishLoading(); return }
            let start = dr.requestedOffset
            let want: Int64 = dr.requestsAllDataToEndOfResource ? total - start : Int64(dr.requestedLength)
            let end = min(total, start + want)
            var cursor = max(start, dr.currentOffset)
            // 跳着读：当前条拖进度条，或任何条读文件尾部的 moov → 给一个临时窗口，不受播放前瞻限制。
            // 预热中的条正常往后读不放开（否则每次重发请求都多下 8 秒，省流量就白做了）
            e.lock.lock(); let shape = e.shape; e.lock.unlock()
            if let h = DYStreamStore.shared.horizon(e), let shape, cursor > h + DYStreamPlan.jumpSlack,
               DYStreamStore.shared.isCurrent(e.id) || cursor > shape.total * 9 / 10 {
                e.lock.lock(); e.windows = Array((e.windows + [DYStreamPlan.jumpWindow(from: cursor, shape: shape)]).suffix(4)); e.lock.unlock()
            }
            // 整条已经在正式缓存里（Wi-Fi 下整条预下好了）：直接从那个文件给，不再联网
            if let whole = DYVideoCache.localURL(e.id), let h = try? FileHandle(forReadingFrom: whole) {
                defer { try? h.close() }
                let size = Int64((try? whole.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if size == total {
                    try? h.seek(toOffset: UInt64(cursor))
                    while cursor < end {
                        try Task.checkCancellation()
                        guard let d = try h.read(upToCount: Int(min(end - cursor, 2 * 1024 * 1024))), !d.isEmpty else { break }
                        dr.respond(with: d); cursor += Int64(d.count)
                    }
                    if cursor >= end { req.finishLoading(); return }
                }
            }
            // 这个请求多久没有真正拿到数据了：播放器在等，而「等到哪下到哪」又不放行时会互相卡死，
            // 表现就是画面一直黑着等十几秒（滑回上一条最容易踩到）。超过 4 秒就强制放开一小段。
            var stalledAt = Date()
            while cursor < end {
                try Task.checkCancellation()
                // 1) 本地有：直接给
                e.lock.lock()
                let local = DYStreamPlan.contiguous(from: cursor, in: e.ranges)
                e.lock.unlock()
                if local > 0 {
                    let n = Int(min(local, end - cursor, 2 * 1024 * 1024))
                    e.lock.lock(); let d = e.read(cursor, n); e.lock.unlock()
                    guard let d, !d.isEmpty else { throw URLError(.cannotOpenFile) }
                    dr.respond(with: d)
                    cursor += Int64(d.count)
                    stalledAt = Date()
                    continue
                }
                // 2) 别的请求正在下这段：等它写进来（每 60ms 看一次），不重复下
                // 先在锁外算好：horizon() 自己要拿 e.lock，NSLock 不可重入，锁里再调会死锁
                // （2026-11-20 真机：上一版在锁里调 horizon → 加载线程卡死，画面冻住）
                let horizon = DYStreamStore.shared.horizon(e) ?? total
                let starving = DYStreamStore.shared.isStarving(e.id)
                let stalledFor = Date().timeIntervalSince(stalledAt)
                e.lock.lock()
                if e.inflight.contains(where: { $0.contains(cursor) }) {
                    e.lock.unlock()
                    try await Task.sleep(for: .milliseconds(60))
                    continue
                }
                // 3) 允许范围内就拉，否则挂起等播放位置推进
                var allowed = DYStreamPlan.allowedEnd(for: cursor, horizon: horizon, windows: e.windows)
                // 当前条播放器在等数据（没起播 / 卡住）：放开 1MB，不让「等播放推进」和「等数据」互相卡死
                // （真机：分片 MP4 起播前要先读到 512KB 之后，被允许范围拦住，等了 20 秒）
                // 但每条最多多放 2MB（真机：28 分钟的长视频没起播，这条规则一路放开下了 32MB）
                if starving, cursor < horizon + 2 * 1024 * 1024 {
                    allowed = max(allowed, min(total, cursor + DYStreamPlan.minFetchBytes))
                }
                // 4 秒没拿到任何数据：别再让播放器陪着等（可能是这条已经不是「当前条」，
                // 上限只放到开头几秒，而播放位置早过了那儿 → 请求永远被挂起）
                if stalledFor > 4 {
                    allowed = max(allowed, min(total, cursor + DYStreamPlan.minFetchBytes))
                }
                var fetch = DYStreamPlan.nextFetch(need: cursor, ranges: e.ranges, total: total, allowed: allowed)
                if let f = fetch, let busy = e.inflight.map(\.lowerBound).filter({ $0 > f.lowerBound && $0 < f.upperBound }).min() {
                    fetch = f.lowerBound..<busy
                }
                if let f = fetch { e.inflight.append(f) }
                e.lock.unlock()
                guard let fetch else {
                    try await park(seconds: 2)
                    continue
                }
                defer { e.lock.lock(); e.inflight.removeAll { $0 == fetch }; e.lock.unlock() }
                var fed = cursor
                try await download(e, fetch) { data in
                    // 只喂播放器要的那部分（下载块的尾巴可能超出这次请求）
                    let room = end - fed
                    guard room > 0 else { return }
                    let piece = Int64(data.count) <= room ? data : data.prefix(Int(room))
                    dr.respond(with: piece)
                    fed += Int64(piece.count)
                }
                // 200 整条回来时没直接喂（fed 没动），下一轮从本地读
                if fed > cursor { stalledAt = Date() }
                cursor = fed
            }
            req.finishLoading()
        } catch is CancellationError {
            // 播放器不要了（划走 / 换条）：什么都不做
        } catch {
            if !Task.isCancelled {
                DYLiveModel.log("DDSTREAM err \(e.id.suffix(6)) \((error as NSError).domain)/\((error as NSError).code)")
                req.finishLoading(with: error)
            }
        }
    }

    /// 拿文件总大小（第一次）：取开头 probeBytes，顺便存下来；同时来的请求共用一次
    private func ensureInfo(_ e: DYStreamEntry) async throws {
        e.lock.lock()
        if e.total != nil { e.lock.unlock(); return }
        let t: Task<Void, Error>
        if let running = e.infoTask { t = running } else {
            t = Task { try await self.download(e, 0..<DYStreamPlan.probeBytes, sink: nil) }
            e.infoTask = t
        }
        e.lock.unlock()
        do { try await t.value } catch {
            e.lock.lock(); if e.infoTask == t { e.infoTask = nil }; e.lock.unlock()
            throw error
        }
    }

    /// 拉一段网络数据：写进稀疏文件，同时按块喂给播放器（sink）
    private func download(_ e: DYStreamEntry, _ range: Range<Int64>, sink: ((Data) -> Void)?) async throws {
        var lastError: Error = URLError(.badServerResponse)
        e.lock.lock()
        // 锁定了来源就只用它（+ 它的跳转结果）；还没锁定按候选顺序试
        var candidates = e.source.map { [e.resolved, $0].compactMap { $0 } } ?? e.sources
        if let s = e.source, !candidates.contains(s) { candidates.append(s) }
        if e.source != nil { candidates += e.sources.filter { !candidates.contains($0) } }
        let knownTotal = e.total
        e.lock.unlock()
        for target in candidates {
            try Task.checkCancellation()
            var r = URLRequest(url: target)
            DYMedia.headers.forEach { r.setValue($1, forHTTPHeaderField: $0) }
            r.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            do {
                // 按块收（URLSession 每次给几十 KB），不再逐字节 `for try await b in bytes`：
                // 逐字节一条 10MB 视频就是一千万次异步迭代，真机分析里是后台 CPU 第一大户（发烫原因之一）
                let chunks = DYChunkStream(session: session, request: r)
                let resp = try await chunks.response()
                defer { chunks.cancel() }
                #if DEBUG
                DYLiveModel.log("DDSTREAMNET \(e.id.suffix(6)) \((resp as? HTTPURLResponse)?.statusCode ?? -1) range=\(range.lowerBound)-\(range.upperBound)")
                #endif
                guard let http = resp as? HTTPURLResponse, http.statusCode == 206 || http.statusCode == 200 else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    if target == e.resolved { e.lock.lock(); e.resolved = nil; e.lock.unlock() }
                    lastError = URLError(.badServerResponse, userInfo: ["status": code])
                    continue
                }
                var total: Int64?
                if http.statusCode == 206, let cr = http.value(forHTTPHeaderField: "Content-Range"),
                   let slash = cr.split(separator: "/").last { total = Int64(slash) }
                else if http.statusCode == 200, http.expectedContentLength > 0 { total = http.expectedContentLength }
                // 换了地址但文件大小不一样 = 另一个清晰度的文件，字节不能混进来
                if let knownTotal, let total, knownTotal != total {
                    lastError = URLError(.badServerResponse)
                    continue
                }
                e.lock.lock()
                if e.total == nil { e.total = total }
                if e.source == nil { e.source = target }
                if let final = http.url, final != target { e.resolved = final }
                e.lock.unlock()
                // 200 = 服务器不认 Range，回来的是整条：从 0 写，不直接喂（serve 循环会从本地读）
                var offset = http.statusCode == 206 ? range.lowerBound : 0
                let feed = http.statusCode == 206 ? sink : nil
                var buf = Data(); buf.reserveCapacity(64 * 1024)
                func flush() throws {
                    try Task.checkCancellation()
                    e.lock.lock(); e.write(buf, at: offset); e.lock.unlock()
                    feed?(buf)
                    DYStreamStore.shared.noteFetched(Int64(buf.count))
                    offset += Int64(buf.count)
                    buf.removeAll(keepingCapacity: true)
                }
                for try await chunk in chunks.data {
                    buf.append(chunk)
                    if buf.count >= 64 * 1024 { try flush() }
                }
                if !buf.isEmpty { try flush() }
                e.lock.lock(); e.saveMeta(); e.lock.unlock()
                DYStreamStore.shared.finishIfComplete(e)
                return
            } catch {
                e.lock.lock(); e.saveMeta(); e.lock.unlock()
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                if target == e.resolved { e.lock.lock(); e.resolved = nil; e.lock.unlock() }
                lastError = error
            }
        }
        throw lastError
    }
}


/// CDN 连接预热的回调：拿到响应头（握手已完成）立刻取消，不下载正文。
/// 连接留在 session 池里，接下来真正的 Range 请求直接复用，省掉一次握手。
final class DYPreconnectDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = DYPreconnectDelegate()
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
    }
}

/// 用 dataTask + delegate 按块收数据（替代逐字节的 URLSession.AsyncBytes）
final class DYChunkStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let data: AsyncThrowingStream<Data, Error>
    private let cont: AsyncThrowingStream<Data, Error>.Continuation
    private var task: URLSessionDataTask?
    private let lock = NSLock()
    private var respCont: CheckedContinuation<URLResponse, Error>?
    private var gotResponse: URLResponse?
    private var failed: Error?

    init(session: URLSession, request: URLRequest) {
        var c: AsyncThrowingStream<Data, Error>.Continuation!
        data = AsyncThrowingStream(bufferingPolicy: .unbounded) { c = $0 }
        cont = c
        super.init()
        let t = session.dataTask(with: request)
        t.delegate = self
        task = t
        t.resume()
    }

    func response() async throws -> URLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<URLResponse, Error>) in
                lock.lock()
                if let r = gotResponse { lock.unlock(); k.resume(returning: r); return }
                if let e = failed { lock.unlock(); k.resume(throwing: e); return }
                respCont = k
                lock.unlock()
            }
        } onCancel: { self.cancel() }
    }

    func cancel() { task?.cancel() }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); gotResponse = response; let k = respCont; respCont = nil; lock.unlock()
        k?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        cont.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let k = respCont; respCont = nil
        if let error { failed = error }
        lock.unlock()
        if let error {
            k?.resume(throwing: error)
            cont.finish(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error)
        } else {
            k?.resume(throwing: URLError(.badServerResponse))
            cont.finish()
        }
    }
}
