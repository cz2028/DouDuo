// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CoreMedia

/// 直播拉流。抖音的直播线路现在基本是 H.265，HLS 里的 H.265 系统播放器只出声不出画，
/// 所以走 FLV：一条 HTTP 长连接，拆出压缩数据，直接交给系统硬解和音画同步。
final class DYLiveFLV: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum State: Sendable { case waiting, playing, failed }

    let layer = AVSampleBufferDisplayLayer()
    /// 都在主线程回调
    var onState: (@MainActor (State) -> Void)?
    var onSize: (@MainActor (CGSize) -> Void)?

    // 以下全部只在 queue 上碰
    private let queue = DispatchQueue(label: "awe.live", qos: .userInitiated)
    private let video: AVSampleBufferVideoRenderer
    private let audio = AVSampleBufferAudioRenderer()
    private let sync = AVSampleBufferRenderSynchronizer()
    private var session: URLSession?
    private var streams: [URL] = []
    private var attempt = 0
    private var buffer = Data()
    private var skippedHeader = false
    private var videoFormat: CMVideoFormatDescription?
    private var audioFormat: CMAudioFormatDescription?
    private var audioConfig = Data()
    /// 一包声音多长，按采样数算
    private var packetLength = CMTime(value: 1024, timescale: 48000)
    /// 下一包声音该接在哪
    private var nextAudio: CMTime?
    private var hasKeyframe = false
    private var first: Double?
    private var last = 0.0
    private var isPlaying = false
    private var timer: DispatchSourceTimer?
    private var idleSince = Date.now
    private var closed = false
    private var heldAt: Date?
    /// 在播却没出画面的时长；跳过了几条没画面的线路
    private var dark = 0.0, skipped = 0
    #if DEBUG
    private var beats = 0
    #endif

    /// 攒够这么多秒再开播 / 落后超过这么多就稍微加速追上
    private static let startBuffer = 0.8, maxLag = 4.0

    override init() {
        video = layer.sampleBufferRenderer
        super.init()
        layer.videoGravity = .resizeAspectFill
        sync.addRenderer(video)
        sync.addRenderer(audio)
        audio.audioTimePitchAlgorithm = .timeDomain
    }

    func open(_ urls: [URL]) {
        queue.async { [self] in
            streams = urls
            attempt = 0
            skipped = 0
            closed = false
            heldAt = nil
            connect()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.25, repeating: 0.25)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    /// 静音开关
    func setMuted(_ on: Bool) {
        queue.async { [self] in audio.isMuted = on }
    }

    func close() {
        queue.async { [self] in
            closed = true
            timer?.cancel()
            timer = nil
            session?.invalidateAndCancel()
            session = nil
            sync.setRate(0, time: .zero)
            video.flush(removingDisplayedImage: true) {}
            audio.flush()
        }
    }

    /// 停住时画面留在最后一帧，数据照收；停得久了就重新连
    func hold(_ on: Bool) {
        queue.async { [self] in
            guard !closed, on != (heldAt != nil) else { return }
            if on {
                heldAt = .now
                sync.rate = 0
                return
            }
            let since = heldAt.map { Date.now.timeIntervalSince($0) } ?? 0
            heldAt = nil
            guard isPlaying else { return }
            if since > 15 { connect(); return }
            sync.setRate(1, time: CMTime(seconds: max(sync.currentTime().seconds, last - 1.2), preferredTimescale: 1000))
        }
    }

    // MARK: 连接

    private func connect() {
        session?.invalidateAndCancel()
        guard !closed else { return }
        guard !streams.isEmpty, attempt < streams.count + 3 else { report(.failed); return }
        let url = streams[(attempt + skipped) % streams.count]
        dark = 0
        attempt += 1
        reset()
        report(.waiting)
        idleSince = .now
        let q = OperationQueue()
        q.underlyingQueue = queue
        q.maxConcurrentOperationCount = 1
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.timeoutIntervalForRequest = 10
        c.httpAdditionalHeaders = DYMedia.liveHeaders
        let s = URLSession(configuration: c, delegate: self, delegateQueue: q)
        session = s
        s.dataTask(with: url).resume()
        DYLiveModel.log("DDLIVE open \(url.lastPathComponent)")
    }

    private func reset() {
        buffer.removeAll(keepingCapacity: true)
        skippedHeader = false
        videoFormat = nil
        audioFormat = nil
        audioConfig = Data()
        restartClock()
    }

    private func restartClock() {
        hasKeyframe = false
        first = nil
        last = 0
        nextAudio = nil
        isPlaying = false
        sync.setRate(0, time: .zero)
        video.flush()
        audio.flush()
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let ok = (r as? HTTPURLResponse).map { $0.statusCode == 200 } ?? false
        if !ok { DYLiveModel.log("DDLIVE http \((r as? HTTPURLResponse)?.statusCode ?? 0)") }
        completionHandler(ok ? .allow : .cancel)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) {
        guard s === session else { return }
        idleSince = .now
        buffer.append(d)
        parse()
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        guard s === session, !closed else { return }
        DYLiveModel.log("DDLIVE end \(e?.localizedDescription ?? "eof")")
        // 断了：主播下播或线路抖动，换下一条再试
        queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.connect() }
    }

    // MARK: 拆包

    private func parse() {
        buffer.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var i = 0
            if !skippedHeader {
                guard p.count >= 13 else { return }
                i = 13
                skippedHeader = true
            }
            func u24(_ o: Int) -> Int { Int(p[o]) << 16 | Int(p[o + 1]) << 8 | Int(p[o + 2]) }
            while i + 11 <= p.count {
                let size = u24(i + 1)
                guard i + 11 + size + 4 <= p.count else { break }
                let ms = u24(i + 4) | Int(p[i + 7]) << 24
                let body = UnsafeRawBufferPointer(rebasing: p[(i + 11)..<(i + 11 + size)])
                if p[i] == 9 { readVideo(body, ms) } else if p[i] == 8 { readAudio(body, ms) }
                i += 11 + size + 4
            }
            consumed = i
        }
        if consumed > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed)); consumed = 0 }
    }
    private var consumed = 0

    private func readVideo(_ b: UnsafeRawBufferPointer, _ ms: Int) {
        guard b.count > 5 else { return }
        let key: Bool, isHEVC: Bool, type: Int, head: Int
        var offset = 0
        if b[0] & 0x80 != 0 {
            // 新版 FLV：四字符编码名
            key = (b[0] >> 4) & 7 == 1
            isHEVC = b[1] == 0x68
            let t = Int(b[0] & 0x0f)
            if t == 0 { type = 0; head = 5 } else if t == 1, b.count > 8 { type = 1; head = 8; offset = signed24(b, 5) } else if t == 3 { type = 1; head = 5 } else { return }
        } else {
            let codec = b[0] & 0x0f
            guard codec == 7 || codec == 12 else { return }
            key = b[0] >> 4 == 1
            isHEVC = codec == 12
            type = Int(b[1])
            head = 5
            offset = signed24(b, 2)
        }
        let body = UnsafeRawBufferPointer(rebasing: b[head...])
        if type == 0 {
            guard let f = isHEVC ? Self.hevcFormat(body) : Self.avcFormat(body) else { return }
            videoFormat = f
            let d = CMVideoFormatDescriptionGetPresentationDimensions(f, usePixelAspectRatio: true, useCleanAperture: true)
            DYLiveModel.log("DDLIVE video \(isHEVC ? "hevc" : "avc") \(Int(d.width))x\(Int(d.height))")
            Task { @MainActor [weak self] in self?.onSize?(d) }
            return
        }
        guard type == 1, let format = videoFormat, !body.isEmpty else { return }
        checkJump(ms)
        guard hasKeyframe || key else { return }
        hasKeyframe = true
        guard let block = Self.block(body) else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(ms + offset), timescale: 1000),
                                        decodeTimeStamp: CMTime(value: Int64(ms), timescale: 1000))
        var size = body.count, out: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                  sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &out)
        guard let out else { return }
        if !key, let a = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: true), CFArrayGetCount(a) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if video.status == .failed || video.requiresFlushToResumeDecoding { video.flush(); hasKeyframe = key; if !key { return } }
        video.enqueue(out)
        arrived(Double(ms) / 1000)
    }

    private func readAudio(_ b: UnsafeRawBufferPointer, _ ms: Int) {
        guard b.count > 2, b[0] >> 4 == 10 else { return }
        let body = UnsafeRawBufferPointer(rebasing: b[2...])
        if b[1] == 0 { setAudioFormat(Data(body)); return }
        // 有画面的流等第一个关键帧，声音不抢跑
        guard let format = audioFormat, hasKeyframe, let block = Self.block(body) else { return }
        var packet = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(body.count)), out: CMSampleBuffer?
        // 流里的时间只精确到毫秒，一包却是 21.33 毫秒：照着排，每两包之间不是缺一点就是叠一点，每秒响四十多下，听着就是电流声。
        // 所以按采样数一包接一包排，只有和流里的时间差得多了（丢包、重推流）才重新对一次
        let stamp = Double(ms) / 1000
        var at = nextAudio ?? CMTime(seconds: stamp, preferredTimescale: packetLength.timescale)
        if abs(at.seconds - stamp) > 0.08 {
            DYLiveModel.log("DDLIVE audio resync \(Int((stamp - at.seconds) * 1000))ms")
            at = CMTime(seconds: stamp, preferredTimescale: packetLength.timescale)
        }
        nextAudio = at + packetLength
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                                             presentationTimeStamp: at, packetDescriptions: &packet, sampleBufferOut: &out)
        if let out { audio.enqueue(out) }
        arrived(Double(ms) / 1000)
    }

    private func signed24(_ b: UnsafeRawBufferPointer, _ i: Int) -> Int {
        let v = Int(b[i]) << 16 | Int(b[i + 1]) << 8 | Int(b[i + 2])
        return v & 0x800000 != 0 ? v - 0x1000000 : v
    }

    private static func block(_ b: UnsafeRawBufferPointer) -> CMBlockBuffer? {
        var out: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: b.count, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: b.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &out) == noErr,
              let out, let base = b.baseAddress,
              CMBlockBufferReplaceDataBytes(with: base, blockBuffer: out, offsetIntoDestination: 0, dataLength: b.count) == noErr else { return nil }
        return out
    }

    // MARK: 编码参数

    private static func avcFormat(_ b: UnsafeRawBufferPointer) -> CMVideoFormatDescription? {
        guard b.count > 7 else { return nil }
        var sets: [[UInt8]] = [], i = 5
        for mask in [UInt8(0x1f), 0xff] {
            guard i < b.count else { return nil }
            let n = Int(b[i] & mask)
            i += 1
            for _ in 0..<n { guard let s = nal(b, &i) else { return nil }; sets.append(s) }
        }
        return withPointers(sets) { p, sizes, n in
            var f: CMFormatDescription?
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: n, parameterSetPointers: p, parameterSetSizes: sizes,
                                                                nalUnitHeaderLength: Int32(b[4] & 3) + 1, formatDescriptionOut: &f)
            return f
        }
    }

    private static func hevcFormat(_ b: UnsafeRawBufferPointer) -> CMVideoFormatDescription? {
        guard b.count > 23 else { return nil }
        var sets: [[UInt8]] = [], i = 23
        for _ in 0..<Int(b[22]) {
            guard i + 3 <= b.count else { return nil }
            let type = b[i] & 0x3f, n = Int(b[i + 1]) << 8 | Int(b[i + 2])
            i += 3
            // 只要 VPS / SPS / PPS
            for _ in 0..<n { guard let s = nal(b, &i) else { return nil }; if (32...34).contains(type) { sets.append(s) } }
        }
        return withPointers(sets) { p, sizes, n in
            var f: CMFormatDescription?
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: n, parameterSetPointers: p, parameterSetSizes: sizes,
                                                                nalUnitHeaderLength: Int32(b[21] & 3) + 1, extensions: nil, formatDescriptionOut: &f)
            return f
        }
    }

    private static func nal(_ b: UnsafeRawBufferPointer, _ i: inout Int) -> [UInt8]? {
        guard i + 2 <= b.count else { return nil }
        let n = Int(b[i]) << 8 | Int(b[i + 1])
        guard n > 0, i + 2 + n <= b.count else { return nil }
        defer { i += 2 + n }
        return Array(b[(i + 2)..<(i + 2 + n)])
    }

    private static func withPointers(_ sets: [[UInt8]], _ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>, Int) -> CMFormatDescription?) -> CMFormatDescription? {
        guard !sets.isEmpty else { return nil }
        let flat = sets.flatMap { $0 }, sizes = sets.map(\.count)
        return flat.withUnsafeBufferPointer { f in
            var at = 0
            let p = sizes.map { n in defer { at += n }; return f.baseAddress! + at }
            return body(p, sizes, sets.count)
        }
    }

    /// AAC：把参数包成 ES 描述，让系统自己认是普通 AAC 还是 HE-AAC
    private func setAudioFormat(_ asc: Data) {
        guard !asc.isEmpty, asc.count < 80, asc != audioConfig else { return }
        let specific = [UInt8](arrayLiteral: 0x05, UInt8(asc.count)) + asc
        let config = [UInt8](arrayLiteral: 0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0) + specific
        let body = [UInt8](arrayLiteral: 0, 0, 0, 0x04, UInt8(config.count)) + config + [0x06, 0x01, 0x02]
        let esds = [UInt8](arrayLiteral: 0x03, UInt8(body.count)) + body
        var d = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size), f: CMAudioFormatDescription?
        guard AudioFormatGetProperty(kAudioFormatProperty_ASBDFromESDS, UInt32(esds.count), esds, &size, &d) == noErr,
              CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: esds.count, magicCookie: esds,
                                             extensions: nil, formatDescriptionOut: &f) == noErr else { DYLiveModel.log("DDLIVE audio config rejected"); return }
        audioFormat = f
        audioConfig = asc
        packetLength = CMTime(value: CMTimeValue(d.mFramesPerPacket > 0 ? d.mFramesPerPacket : 1024), timescale: CMTimeScale(d.mSampleRate))
        nextAudio = nil
        DYLiveModel.log("DDLIVE audio \(Int(d.mSampleRate)) ch=\(d.mChannelsPerFrame) frames=\(d.mFramesPerPacket)")
    }

    // MARK: 时钟

    /// 主播重推流时时间戳会跳，跳了就从新的位置重来
    private func checkJump(_ ms: Int) {
        let t = Double(ms) / 1000
        if first != nil, abs(t - last) > 6 { restartClock() }
    }

    private func arrived(_ t: Double) {
        if first == nil { first = t }
        last = max(last, t)
        guard !isPlaying, heldAt == nil, let first, last - first >= Self.startBuffer else { return }
        let now = sync.currentTime().seconds
        // 第一次从最早的画面开始；中途卡住后从停住的地方接着放
        let from = now >= first && now < last ? now : first
        guard last - from >= Self.startBuffer else { return }
        sync.setRate(1, time: CMTime(seconds: from, preferredTimescale: 1000))
        isPlaying = true
        attempt = 0
        report(.playing)
    }

    private func tick() {
        guard !closed else { return }
        if isPlaying, heldAt == nil {
            let left = last - sync.currentTime().seconds
            if left < 0.05 {
                // 放空了，停住等数据
                sync.rate = 0
                isPlaying = false
                first = sync.currentTime().seconds
                report(.waiting)
            } else if left > Self.maxLag, sync.rate == 1 { sync.rate = 1.1 } else if left < 1.5, sync.rate > 1 { sync.rate = 1 }
        }
        // 声音在走、画面一直不出来：换一条线路
        dark = isPlaying && heldAt == nil && videoFormat != nil && !layer.isReadyForDisplay ? dark + 0.25 : 0
        if dark > 3, skipped < streams.count {
            DYLiveModel.log("DDLIVE no picture, next")
            skipped += 1
            connect()
            return
        }
        #if DEBUG
        beats += 1
        if beats % 12 == 0 { DYLiveModel.log("DDLIVE state=\(video.status.rawValue) err=\(video.error?.localizedDescription ?? "-") flush=\(video.requiresFlushToResumeDecoding) ready=\(video.isReadyForMoreMediaData) t=\(sync.currentTime().seconds) last=\(last) rate=\(sync.rate) frame=\(layer.frame) up=\(layer.superlayer != nil) shown=\(layer.isReadyForDisplay)") }
        #endif
        if Date.now.timeIntervalSince(idleSince) > 8 { DYLiveModel.log("DDLIVE stalled"); connect() }
    }

    private func report(_ s: State) { Task { @MainActor [weak self] in self?.onState?(s) } }
}
