import Foundation
import MediaPlayer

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
    private var artServerCooldown: [String: TimeInterval] = [:]
    private var artRetryTimer: Timer?
    private var lyricsSync = LyricsDisplaySync()
    private var replay=MediaMetadataReplay()
    private(set) var metadata = AMSMetadata()
    init() { startArtRetry() }
    func receiveAMS(_ data: Data) {
        let generation=metadata.generation
        guard metadata.receive(data) else { return }
        if generation != metadata.generation {replay.reset()}
        BleLink.shared.mediaSongInfo = metadata.summary
        refresh()
    }
    func resetAMS() {
        metadata.reset(); replay.reset(); lyricsSync.reset(); LyricsBridge.shared.stop(); lastText = ""; lastState = ""; lastArtKey = ""; artFetchKey = ""; artServerCooldown.removeAll()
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
        artRetryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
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
    private func sendAlbumArt(title: String, artist: String) {
        let key = title + "|" + artist
        guard availableArt(), key != lastArtKey else { return }
        let base = Settings.shared.mediaServerUrlInUse
        if !base.isEmpty, let url = coverURL(base: base, title: title, artist: artist) {
            guard artFetchKey != key, (artServerCooldown[key] ?? 0) < Date().timeIntervalSince1970 else { return }
            artFetchKey = key
            let currentGen = metadata.generation
            var request = URLRequest(url: url); request.timeoutInterval = 10
            request.setValue("MotoPeek/1.0 (iOS; album cover)", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
                let img = (error == nil && (response as? HTTPURLResponse)?.statusCode == 200) ? data.flatMap { UIImage(data: $0) } : nil
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if self.artFetchKey == key { self.artFetchKey = "" }
                    guard self.metadata.generation == currentGen, self.availableArt(), self.lastArtKey != key else { return }
                    if let img = img {
                        self.transmitAlbumArt(img, key: key)
                    } else {
                        self.artServerCooldown[key] = Date().timeIntervalSince1970 + 300  // 5 分钟内不再重复查这首
                        self.sendSystemArtwork(title: title, artist: artist, key: key)
                    }
                }
            }.resume()
            return
        }
        sendSystemArtwork(title: title, artist: artist, key: key)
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
    private func transmitAlbumArt(_ img: UIImage, key: String) {
        let size = CGSize(width: 128, height: 128)
        let renderer = UIGraphicsImageRenderer(size: size)
        let square = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        guard let cg = square.cgImage else { return }
        let w = 128, h = 128
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rgb565 = Data(); rgb565.reserveCapacity(w * h * 2)
        for i in 0..<(w * h) {
            let r = rgba[i*4], g = rgba[i*4+1], b = rgba[i*4+2]
            let v = UInt16(((Int(r) & 0xF8) << 8) | ((Int(g) & 0xFC) << 3) | (Int(b) >> 3))
            rgb565.append(UInt8(v >> 8)); rgb565.append(UInt8(v & 0xFF))
        }
        lastArtKey = key
        let artId = abs(key.hashValue % 65536)
        BleLink.shared.sendBulk(type: 5, id: artId, data: rgb565)
    }
    private func availableArt() -> Bool {
        // 音乐页可见且蓝牙就绪时才发，避免无谓传输
        return BleLink.shared.isReady && BleLink.shared.verified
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
            let changed = action == "T" ? (self.player.playbackState == .playing) != wasPlaying : self.player.nowPlayingItem?.persistentID != before
            BleLink.shared.sendOnce(changed ? "#ZACK,3" : "#ZACK,4")
            self.refresh(force: true)
        }
    }
}
