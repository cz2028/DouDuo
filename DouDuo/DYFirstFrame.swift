import AVFoundation
import UIKit

/// 「下一条视频」的第一帧：直接从视频流解一张图当封面用。
/// 抖音网页接口给的 cover 是 440x330 的 4:3 缩略图，竖屏视频套上去又糊又放大；自己解首帧，
/// 比例和真画面完全一致，出画面时不会「先放大再纠正」。
/// 只解码不建播放器，代价小，可以提前给后面几条并行准备。
@MainActor
enum DYFirstFrame {
    private static let mem = NSCache<NSString, UIImage>()
    private static var pending: Set<String> = []

    /// 原来 mem 没有任何上限，每刷一条就加一张 720×1280 解码图且从不清理。
    /// 按字节计费：12-09 从 8 张/30MB 降到 5 张/20MB，只保留当前及紧邻几条，
    /// 切后台/截图时少占一块；淘汰后回退到网络封面，不再重复解首帧。
    private static var configured = false
    private static func configureIfNeeded() {
        guard !configured else { return }
        configured = true
        mem.countLimit = 5
        mem.totalCostLimit = 20 * 1024 * 1024
    }
    /// 解码队列：并发 2，避免抢当前视频的带宽
    private static let queue = DispatchQueue(label: "douduo.firstframe", qos: .utility, attributes: .concurrent)

    static func clearMemory() { mem.removeAllObjects() }

    static func cached(_ id: String) -> UIImage? {
        configureIfNeeded()
        return mem.object(forKey: id as NSString)
    }

    /// 当前页及其后若干条准备首帧（已在内存/在解的跳过）
    static func prefetch(_ items: [DYAweme], from index: Int, ahead: Int = 3) {
        guard items.indices.contains(index) else { return }
        let window = items[index...].prefix(ahead + 1)
        for a in window {
            guard a.images.isEmpty, let s = a.play, let remote = URL(string: s) else { continue }
            if cached(a.id) != nil || pending.contains(a.id) { continue }
            pending.insert(a.id)
            // 边下边播开着时不另外联网解首帧（会多下一份开头数据）：本地有整条才解，否则用封面
            let local = DYVideoCache.localURL(a.id)
            if DYStream.enabled, local == nil { continue }
            let url = local ?? remote
            let id = a.id
            queue.async {
                let generated = decode(url)
                DispatchQueue.main.async {
                    pending.remove(id)
                    if let generated {
                        let cost = generated.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
                        mem.setObject(generated, forKey: id as NSString, cost: cost)
                    }
                }
            }
        }
    }

    private static func decode(_ url: URL) -> UIImage? {
        let asset = url.isFileURL ? AVURLAsset(url: url) : DYMedia.asset(url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 720, height: 1280)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)
        if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
            return UIImage(cgImage: cg)
        }
        return nil
    }
}
