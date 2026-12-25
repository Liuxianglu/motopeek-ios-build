import Foundation
import MediaPlayer
import CoreImage
import UIKit

/// HID controls the active player; AMS metadata arrives from the round screen.
/// The optional App control mode uses the system Music player.
final class MusicBridge {
    static let shared = MusicBridge()
    private lazy var player = MPMusicPlayerController.systemMusicPlayer
    private var observing = false
    private var lastText = ""
    private var lastState = ""
    private var lastArtKey = ""
    private var artFetchKey = ""
    private var artRetryTimer: Timer?
    private var lyricsSync = LyricsDisplaySync()
    private var replay=MediaMetadataReplay()
    private(set) var metadata = AMSMetadata()

    // MARK: - 专辑封面缓存（让切歌后半秒内出图）
    /// 已成功取到的封面：key -> 图片二进制。切回同一首歌直接秒发，不再联网。
    private var artCache: [String: Data] = [:]
    /// 整屏模糊背景缓存：key -> RGB565（专辑封面高斯模糊+压暗），随清晰封面一起缓存
    private var blurCache: [String: Data] = [:]
    /// 取不到的歌：key -> 失效时间。避免每 1.5 秒重复打服务器。
    private var artMisses: [String: TimeInterval] = [:]
    private var artCacheOrder: [String] = []
    private let artCacheLimit = 32
    private let artMissTTL: TimeInterval = 600

    init() { startArtRetry() }
    func receiveAMS(_ data: Data) {
        let generation=metadata.generation
        guard metadata.receive(data) else { return }
        if generation != metadata.generation {replay.reset()}
        BleLink.shared.mediaSongInfo = metadata.summary
        refresh()
    }
    func resetAMS() {
        metadata.reset(); replay.reset(); lyricsSync.reset(); LyricsBridge.shared.stop(); lastText = ""; lastState = ""; lastArtKey = ""; artFetchKey = ""
        BleLink.shared.mediaSongInfo = ""
    }
    func syncMode() {
        guard BleLink.shared.mediaHIDSupported else { return }
        BleLink.shared.sendOnce(Settings.shared.musicHID ? "#HM,1" : "#HM,0")
        syncLyrics()
        pollMetadata(force:true)
    }
    func pollMetadata(force:Bool=false) {
        guard Settings.shared.musicHID,BleLink.shared.isReady,BleLink.shared.verified,BleLink.shared.mediaHIDSupported else {return}
        if replay.request(now:ProcessInfo.processInfo.systemUptime,needed:metadata.needsReplay,force:force) {BleLink.shared.sendOnce("#AMS?")}
    }
    func syncLyrics(force: Bool = false) {
        let desired = Settings.shared.musicLyrics && Settings.shared.musicHID
        let changed = lyricsSync.desired != desired
        lyricsSync.configure(desired, force: force)
        if !desired { LyricsBridge.shared.stop() }
        guard let command = lyricsSync.command(now: ProcessInfo.processInfo.systemUptime, ready: BleLink.shared.isReady || force || changed) else { return }
        BleLink.shared.sendLyricsMode(command)
    }
    func lyricsReply(_ enabled: Bool) { lyricsSync.acknowledge(enabled); syncLyrics() }
    func authorize() {
        MPMediaLibrary.requestAuthorization { _ in
            DispatchQueue.main.async { self.refresh(force: true) }
        }
    }
    /// 网易云等播放器切歌时 nowPlayingInfo.artwork 往往晚于歌名更新，
    /// 且 MPMediaItemArtwork.image(at:) 对某些尺寸返回 nil。定时补发直到真实封面送达。
    private func startArtRetry() {
        guard artRetryTimer == nil else { return }
        artRetryTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.retryAlbumArt()
        }
    }
    private func retryAlbumArt() {
        guard Settings.shared.musicHID, BleLink.shared.isReady, BleLink.shared.verified,
              metadata.ready, !metadata.title.isEmpty else { return }
        sendAlbumArt(title: metadata.title, artist: metadata.artist)
    }
    func refresh(force: Bool = false) {
        if Settings.shared.musicHID {
            LyricsBridge.shared.update(metadata, force: force)
            let ready = BleLink.shared.mediaHIDSupported && BleLink.shared.mediaHIDReady && BleLink.shared.mediaHIDMode
            if metadata.ready {
                let title = metadata.title.isEmpty ? "等待播放器歌曲信息" : metadata.title + (metadata.values[0].partial ? "…" : "")
                let artist = metadata.artist
                publish(title: title, artist: artist, available: !metadata.title.isEmpty, playing: metadata.playing == true, force: force)
            } else {
                publish(title: "蓝牙媒体按键", artist: ready ? "请先在网易云或 QQ 音乐播放歌曲" : "请在 iPhone 蓝牙设置完成配对", available: false, playing: false, force: force)
            }
            return
        }
        LyricsBridge.shared.stop()
        guard MPMediaLibrary.authorizationStatus() == .authorized else {
            publish(title: "请在手机授权 Apple Music", artist: "仅支持系统音乐 App", available: false, playing: false, force: force)
            return
        }
        if !observing {
            observing = true
            player.beginGeneratingPlaybackNotifications()
            NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .MPMusicPlayerControllerNowPlayingItemDidChange, object: player)
            NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .MPMusicPlayerControllerPlaybackStateDidChange, object: player)
        }
        let item = player.nowPlayingItem
        publish(title: item?.title ?? "请先在音乐 App 播放歌曲", artist: item?.artist ?? "Apple Music", available: item != nil, playing: player.playbackState == .playing, force: force)
    }
    @objc private func changed() { DispatchQueue.main.async { self.refresh() } }
    private func publish(title: String, artist: String, available: Bool, playing: Bool, force: Bool) {
        let text = title + "\n" + artist, state = "#Z,\(available ? 1 : 0),\(playing ? 1 : 0),\(available ? 7 : 0)"
        if force || text != lastText {
            lastText = text
            for (slot, value) in [(5, title), (6, artist)] {
                let im = TextImage.render(String(value.prefix(200)), maxW: 360, size: slot == 5 ? 32 : 24, minSize: 18,
                    byteLimit:TextBitmapBudget.bytes(maxWrite:BleLink.shared.maxWrite))
                BleLink.shared.sendImage(slot: slot, w: im?.w ?? 0, h: im?.h ?? 0, data: im?.data ?? Data())
            }
            sendAlbumArt(title: title, artist: artist)
        }
        if force || state != lastState { lastState = state; BleLink.shared.send(state) }
    }

    // MARK: - 真实专辑封面 → 圆屏（bulk type 5，128×128 RGB565 大端）
    /// 优先走自建服务器按歌名查封面（绕开 iOS 读不到别家 App 封面的沙盒限制），
    /// 失败或没配地址时回退系统 MPNowPlayingInfoCenter 封面。
    /// 命中本地缓存时立刻发送（切歌后半秒内出图）。
    private func sendAlbumArt(title: String, artist: String) {
        let key = artKey(title: title, artist: artist)
        guard availableArt(), key != lastArtKey else { return }

        // ① 本地缓存命中：立即发送，不联网
        if let data = artCache[key] {
            transmitAlbumArtData(data, key: key)
            return
        }
        // ② 负缓存：这首歌刚查过没有，不重复打服务器
        if (artMisses[key] ?? 0) > Date().timeIntervalSince1970 { return }
        // ③ 正在请求中
        guard artFetchKey != key else { return }

        let base = Settings.shared.mediaServerUrlInUse
        if !base.isEmpty, let url = coverURL(base: base, title: title, artist: artist) {
            artFetchKey = key
            let currentGen = metadata.generation
            var request = URLRequest(url: url); request.timeoutInterval = 6
            request.setValue("MotoPeek/1.0 (iOS; album cover)", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
                let ok = (error == nil && (response as? HTTPURLResponse)?.statusCode == 200)
                let bytes = ok ? data : nil
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if self.artFetchKey == key { self.artFetchKey = "" }
                    guard self.metadata.generation == currentGen, self.availableArt(), self.lastArtKey != key else { return }
                    if let bytes = bytes, let img = UIImage(data: bytes) {
                        self.transmitAlbumArt(img, key: key)
                    } else {
                        self.artMisses[key] = Date().timeIntervalSince1970 + self.artMissTTL
                        self.sendSystemArtwork(title: title, artist: artist, key: key)
                    }
                }
            }.resume()
            return
        }
        sendSystemArtwork(title: title, artist: artist, key: key)
    }
    /// 缓存键：忽略大小写与多余空白，避免同一首歌因写法差异重复下载
    private func artKey(title: String, artist: String) -> String {
        (title + "|" + artist).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func coverURL(base: String, title: String, artist: String) -> URL? {
        let root = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var url = URLComponents(string: root + "/cover") else { return nil }
        var items = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "artist", value: artist)]
        let token = Settings.shared.mediaServerTokenInUse
        if !token.isEmpty { items.append(URLQueryItem(name: "tk", value: token)) }
        url.queryItems = items
        return url.url
    }
    /// 回退：从系统播放中心取封面（沙盒下常取不到，仅作兜底）
    private func sendSystemArtwork(title: String, artist: String, key: String) {
        guard let info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        let size = CGSize(width: 128, height: 128)
        let image: UIImage?
        if let art = info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork {
            var candidates: [CGSize] = [size, CGSize(width: 256, height: 256), CGSize(width: 512, height: 512)]
            let b = art.bounds.size
            if b.width > 0, b.height > 0 { candidates.append(CGSize(width: b.width, height: b.height)) }
            image = candidates.compactMap { art.image(at: $0) }.first
        } else {
            image = info[MPMediaItemPropertyArtwork] as? UIImage
        }
        guard let img = image else { return }
        transmitAlbumArt(img, key: key)
    }
    /// 封面统一处理：等比放大 + 居中裁切（不拉伸变形）→ 128×128 RGB565 → 缓存 → 发送
    /// 同时生成一张高斯模糊+压暗的整屏背景图（type 6），对齐最新 MotoNav 的音乐页：
    /// 整屏铺实时专辑模糊图，中间唱片上是清晰的封面。
    private func transmitAlbumArt(_ img: UIImage, key: String) {
        guard let data = Self.encodeAlbumArt(img) else { return }
        cacheArt(key: key, data: data)
        transmitAlbumArtData(data, key: key)
        sendBlurArt(for: img, key: key)
    }
    private func transmitAlbumArtData(_ data: Data, key: String) {
        lastArtKey = key
        artMisses.removeValue(forKey: key)
        // 固件只取 bulk 头的低 8 位作为 id，这里必须限制在 0~255，避免不同歌撞 id
        let artId = abs(key.hashValue % 256)
        BleLink.shared.sendBulk(type: 5, id: artId, data: data)
        // 缓存命中路径：模糊背景已随清晰封面一起缓存，直接补发
        if let blur = blurCache[key] {
            BleLink.shared.sendBulk(type: 6, id: artId, data: blur)
        }
    }
    /// 生成并下发整屏模糊背景（type 6）
    private func sendBlurArt(for img: UIImage, key: String) {
        let artId = abs(key.hashValue % 256)
        if let blur = blurCache[key] {
            BleLink.shared.sendBulk(type: 6, id: artId, data: blur)
            return
        }
        guard let blur = Self.encodeAlbumBlur(img) else { return }
        blurCache[key] = blur
        BleLink.shared.sendBulk(type: 6, id: artId, data: blur)
    }
    private func cacheArt(key: String, data: Data) {
        if artCache[key] == nil { artCacheOrder.append(key) }
        artCache[key] = data
        while artCacheOrder.count > artCacheLimit {
            let oldest = artCacheOrder.removeFirst()
            artCache.removeValue(forKey: oldest)
            blurCache.removeValue(forKey: oldest)
        }
    }
    /// 等比缩放并居中裁切到正方形，再转 RGB565
    private static func encodeAlbumArt(_ img: UIImage) -> Data? {
        let side: CGFloat = 128
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        let square = renderer.image { _ in
            let w = img.size.width, h = img.size.height
            guard w > 0, h > 0 else { return }
            let scale = max(side / w, side / h)          // 放大到覆盖整块（contain 之外的 cover）
            let dw = w * scale, dh = h * scale
            img.draw(in: CGRect(x: (side - dw) / 2, y: (side - dh) / 2, width: dw, height: dh))
        }
        guard let cg = square.cgImage else { return nil }
        let w = 128, h = 128
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rgb565 = Data(); rgb565.reserveCapacity(w * h * 2)
        for i in 0..<(w * h) {
            let r = rgba[i*4], g = rgba[i*4+1], b = rgba[i*4+2]
            let v = UInt16(((Int(r) & 0xF8) << 8) | ((Int(g) & 0xFC) << 3) | (Int(b) >> 3))
            rgb565.append(UInt8(v >> 8)); rgb565.append(UInt8(v & 0xFF))
        }
        return rgb565
    }
    /// 整屏背景：封面 cover 裁切 → 高斯模糊 → 压暗 24% → RGB565
    /// 对齐最新 MotoNav 音乐页：整屏是实时专辑模糊图，中间唱片上是清晰封面。
    private static let blurSide: CGFloat = 160
    private static let blurContext = CIContext(options: nil)
    private static func encodeAlbumBlur(_ img: UIImage) -> Data? {
        let side = blurSide
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        let square = renderer.image { _ in
            let w = img.size.width, h = img.size.height
            guard w > 0, h > 0 else { return }
            let scale = max(side / w, side / h)
            let dw = w * scale, dh = h * scale
            img.draw(in: CGRect(x: (side - dw) / 2, y: (side - dh) / 2, width: dw, height: dh))
        }
        guard let cg = square.cgImage else { return nil }
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(CIImage(cgImage: cg), forKey: kCIInputImageKey)
        filter.setValue(14.0, forKey: kCIInputRadiusKey)
        guard let out = filter.outputImage else { return nil }
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        guard let blurred = blurContext.createCGImage(out, from: rect) else { return nil }
        let w = Int(side), h = Int(side)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(blurred, in: rect)
        var rgb565 = Data(); rgb565.reserveCapacity(w * h * 2)
        for i in 0..<(w * h) {
            let r = Int(rgba[i*4]) * 76 / 100          // 压暗 24%，保证前景白色文字可读
            let g = Int(rgba[i*4+1]) * 76 / 100
            let b = Int(rgba[i*4+2]) * 76 / 100
            let v = UInt16(((r & 0xF8) << 8) | ((g & 0xFC) << 3) | (b >> 3))
            rgb565.append(UInt8(v >> 8)); rgb565.append(UInt8(v & 0xFF))
        }
        return rgb565
    }
    private func availableArt() -> Bool {
        // 音乐页可见且蓝牙就绪时才发，避免无谓传输
        return BleLink.shared.isReady && BleLink.shared.verified
    }
    /// 圆屏重连后补发缓存里的封面（不必重新下载）
    func resendCachedCover() {
        guard let title = metadata.title.isEmpty ? nil : metadata.title,
              let key = artCache.keys.first(where: { $0.hasPrefix(title.lowercased()) }) else { return }
        guard let data = artCache[key] else { return }
        lastArtKey = ""
        transmitAlbumArtData(data, key: key)
    }
    func handle(_ action: String) {
        if action == "Q", Settings.shared.musicHID { pollMetadata(force:true) }
        refresh(force: action == "Q")
        guard ["P", "N", "T"].contains(action) else { return }
        // A delayed legacy App event must not also control Music while HID is selected.
        guard !Settings.shared.musicHID else { return }
        guard MPMediaLibrary.authorizationStatus() == .authorized, player.nowPlayingItem != nil else {
            BleLink.shared.sendOnce("#ZACK,5"); return
        }
        BleLink.shared.sendOnce("#ZACK,2")
        let before = player.nowPlayingItem?.persistentID, wasPlaying = player.playbackState == .playing
        switch action {
        case "P": player.skipToPreviousItem()
        case "N": player.skipToNextItem()
        default: wasPlaying ? player.pause() : player.play()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let changed = (self.player.playbackState == .playing) != wasPlaying || self.player.nowPlayingItem?.persistentID != before
            BleLink.shared.sendOnce(changed ? "#ZACK,3" : "#ZACK,4")
            self.refresh(force: true)
        }
    }
}
