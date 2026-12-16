import Foundation
import MediaPlayer
import AVFoundation
import CoreLocation
import UIKit

/// 零操作自动同步：音乐（系统正在播放 / 网易云分享）、天气（按手机定位取实时天气）。
/// 所有数据直接推给圆屏，App 不需要音乐/天气/胎压的手填界面。
final class AutoSync: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = AutoSync()

    @Published var musicStatus = "等待播放"
    @Published var weatherStatus = "等待定位"
    @Published var sourceNote = ""
    @Published var tpmsAlert = false        // 圆屏胎压危险报警回执

    private let ble = BleLink.shared
    private let loc = CLLocationManager()
    private let player = MPMusicPlayerController.systemMusicPlayer
    private var musicTimer: Timer?
    private var weatherTimer: Timer?
    private var lyricTimer: Timer?
    private var lyricLines: [(Double, String)] = []
    private var lyricKey = ""            // 歌词归属的曲目 key，切歌时立即失效
    private var lyricReady = false       // 当前曲目歌词是否已成功拉取
    private var lastKey = ""
    private var lastCoord: CLLocationCoordinate2D?
    // 定位失败时的兜底坐标（北京），保证"立即刷新天气"一定能推数据给圆屏
    private let fallbackCoord = CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)

    // AMS（圆屏读 iPhone 正在播放，网易云等第三方播放器零操作）
    private var ams = AMSMetadata()
    private var amsKey = ""              // title|artist，用于检测切歌
    private var amsAt: Date = Date()     // 收到 PlaybackInfo 的时刻，用于推算进度
    private var amsRate: Double = 1
    private var amsElapsed: Double = 0
    // 系统音量滑块：必须持有持久的 MPVolumeView 实例并从其 subviews 取 UISlider。
    // 之前每次都新建 MPVolumeView() 再取 subviews，实例未加入视图层级时拿不到滑块，
    // 导致圆屏 +/- 音量键"按了没反应"。
    private let volumeView = MPVolumeView(frame: .zero)
    private var volumeSlider: UISlider?
    // 手机系统音量（音量键 / 控制中心 / 耳机）变化 → 实时同步给圆屏显示
    private var volumeObservation: NSKeyValueObservation?
    private var volumePollTimer: Timer?      // KVO 兜底：定时轮询系统音量
    private var lastReportedSystemVol: Int = -1

    func start() {
        MPMediaLibrary.requestAuthorization { _ in }
        loc.delegate = self
        loc.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        loc.requestWhenInUseAuthorization()
        loc.requestLocation()

        musicTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tickMusic() }
        weatherTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in self?.fetchWeather() }
        // 圆屏上的媒体键 → 系统播放器
        MPRemoteCommandCenter.shared().nextTrackCommand.addTarget { _ in self.player.skipToNextItem(); return .success }
        MPRemoteCommandCenter.shared().previousTrackCommand.addTarget { _ in self.player.skipToPreviousItem(); return .success }
        ble.onNotify = { [weak self] s in self?.onDevice(s) }
        ble.onAmsFrame = { [weak self] d in self?.onAmsFrame(d) }
        // 监听手机系统音量变化：按手机音量键 / 耳机调节时，实时回传圆屏同步显示。
        // 之前只有「圆屏→手机」方向，手机→圆屏这一路完全没有，所以手机调音量圆屏不动。
        observeSystemVolume()
        // AMS 歌词按 250ms 推进（与圆屏 A6 进度独立，仅在歌词行变化时推送）
        lyricTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.pushAmsLyrics() }
        setupVolumeSlider()
        tickMusic()
    }

    /// 把持久 MPVolumeView 挂到当前 keyWindow（放到可视区外），拿到系统音量滑块。
    /// MPVolumeView 只有在视图层级里才会创建内部 UISlider。
    private func setupVolumeSlider() {
        func attach() {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let win = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.flatMap { $0.windows }.first
            guard let w = win else { return }
            self.volumeView.frame = CGRect(x: -1000, y: -1000, width: 1, height: 1)
            self.volumeView.isHidden = true
            if self.volumeView.superview == nil { w.addSubview(self.volumeView) }
            self.volumeSlider = self.volumeView.subviews.first { $0 is UISlider } as? UISlider
        }
        if Thread.isMainThread { attach() }
        else { DispatchQueue.main.async(execute: attach) }
    }

    /// 圆屏歌词用逗号分隔字段（#LY1,<内容>），内容里的半角逗号会把它截断，
    /// 中文歌词几乎都含逗号 → 大量歌词显示不全/空白。发送前替换成全角逗号（字库支持，视觉一致）。
    private func safeLyric(_ s: String) -> String {
        s.replacingOccurrences(of: ",", with: "，")
         .replacingOccurrences(of: "\n", with: " ")
         .replacingOccurrences(of: "\r", with: " ")
         .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - AMS 零操作音乐同步（圆屏读 iPhone 正在播放 → 本 App 补封面/歌词）
    private func onAmsFrame(_ d: Data) {
        _ = ams.receive(d)
        guard ams.ready else {
            if !ams.summary.isEmpty { musicStatus = ams.summary }
            return
        }
        // 播放状态与进度：解析 PlaybackInfo
        let parts = ams.values[4].text.split(separator: ",", omittingEmptySubsequences: false)
        if parts.count == 3, let rate = Double(parts[1]), let e = Double(parts[2]) {
            amsRate = rate; amsElapsed = e; amsAt = Date()
        }
        let playing = ams.playing ?? false
        let title = ams.title
        let artist = ams.artist

        if !title.isEmpty {
            let key = title + "|" + artist
            // 只有歌名/歌手真正变了才是切歌。原来写的 `|| changed` 是错的：
            // changed 表示"任一 AMS 字段更新"（进度每秒、封面等都会触发），
            // 导致每秒都当成切歌 → pushTrack 清空歌词并重拉 → 歌词永远定格在第一行，
            // 唱到下一行也不会更新（表现为"歌词跟唱不同步/下面一行不变白"）。
            if key != amsKey {
                amsKey = key
                musicStatus = "零操作同步：\(title) · \(artist)"
                sourceNote = "来自 iPhone 正在播放（\(ams.player.isEmpty ? "系统媒体" : ams.player)）· 圆屏 AMS 直读"
                lastKey = key  // 抑制 Apple Music 回退重复推送
                pushTrack(title: title, artist: artist, artwork: nil)
            }
            // 进度/状态同步给圆屏音乐页（歌词时钟也用这份）
            let pos = Int(currentAmsPosition())
            let dur = Int(ams.duration ?? 0)
            ble.send("#Z,1,\(playing ? 1 : 0),7")
            ble.send("#MP,\(pos),\(dur)")
        }
    }

    /// 由 AMS PlaybackInfo（elapsed + rate + 接收时刻）推算当前秒数
    private func currentAmsPosition() -> TimeInterval {
        let dt = Date().timeIntervalSince(amsAt)
        return max(0, amsElapsed + dt * amsRate)
    }

    private func pushAmsLyrics() {
        guard !ams.title.isEmpty else { return }
        // 只推送属于当前曲目且已成功拉取的歌词；切歌后旧歌词不再推送
        guard lyricReady, lyricKey == (ams.title + "|" + ams.artist), !lyricLines.isEmpty else { return }
        let t = currentAmsPosition()
        var idx = 0
        for (i, l) in lyricLines.enumerated() where l.0 <= t { idx = i }
        let a = safeLyric(lyricLines[idx].1)
        let b = idx + 1 < lyricLines.count ? safeLyric(lyricLines[idx + 1].1) : ""
        ble.send("#LY1,\(a)")
        ble.send("#LY2,\(b)")
    }

    // MARK: - 音乐自动同步
    private func tickMusic() {
        // AMS 模式下（圆屏直读 iPhone），不走 Apple Music 回退，避免覆盖网易云曲目
        if ams.ready && !ams.title.isEmpty { return }
        if let item = player.nowPlayingItem, let t = item.title {
            let a = item.artist ?? "--"
            let key = t + "|" + a
            if key != lastKey {
                lastKey = key
                pushTrack(title: t, artist: a, artwork: item.artwork?.image(at: CGSize(width: 200, height: 200)))
                musicStatus = "自动同步：\(t) · \(a)"
                sourceNote = "系统正在播放（Apple Music / 本地音乐）"
            }
            let pos = Int(max(0, player.currentPlaybackTime))
            let dur = Int(max(1, item.playbackDuration))
            ble.send("#MP,\(pos),\(dur)")
            ble.send("#Z,1,\(player.playbackState == .playing ? 1 : 0),7")
            pushLyrics(at: player.currentPlaybackTime)
        } else if lastKey.isEmpty {
            musicStatus = "未获取到系统正在播放的曲目"
            sourceNote = "iOS 不允许第三方 App 读取网易云等 App 的 Now Playing 元数据；用快捷指令分享到 MotoPeek 即可自动补全歌名/封面/歌词"
        }
    }

    /// 网易云等第三方播放器：iOS 快捷指令「分享 → 打开 URL」motopeek://track?title=..&artist=..
    func applySharedTrack(title: String, artist: String) {
        guard !title.isEmpty else { return }
        lastKey = title + "|" + artist
        musicStatus = "自动同步：\(title) · \(artist)"
        sourceNote = "来自分享 / 快捷指令"
        pushTrack(title: title, artist: artist, artwork: nil)
    }

    private func pushTrack(title: String, artist: String, artwork: UIImage?) {
        ble.send("#MT,\(title)")
        ble.send("#MA,\(artist)")
        // 切歌：旧歌词立即作废并清空圆屏显示，避免"歌名变了歌词不变"
        // lyricKey 先置为当前歌曲 key，歌词尚未就绪时与 lyricLines 空值配合不推送
        lyricKey = title + "|" + artist
        lyricLines = []
        lyricReady = false
        ble.send("#LY1,")
        ble.send("#LY2,")
        if let img = artwork { ble.sendCover(img) }
        else { fetchCover(title: title, artist: artist) }
        fetchLyrics(title: title, artist: artist)
    }

    private func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
    }

    private func fetchCover(title: String, artist: String) {
        let q = enc("\(title) \(artist)")
        guard let url = URL(string: "https://itunes.apple.com/search?term=\(q)&entity=song&limit=1") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] d, _, _ in
            guard let d = d,
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let r = (j["results"] as? [[String: Any]])?.first,
                  let s = r["artworkUrl100"] as? String,
                  let u = URL(string: s.replacingOccurrences(of: "100x100", with: "400x400")),
                  let imgData = try? Data(contentsOf: u), let img = UIImage(data: imgData) else { return }
            DispatchQueue.main.async { self?.ble.sendCover(img) }
        }.resume()
    }

    private func fetchLyrics(title: String, artist: String) {
        let key = title + "|" + artist
        let url = URL(string: "https://lrclib.net/api/search?track_name=\(enc(title))&artist_name=\(enc(artist))")
        guard let url else { return }
        URLSession.shared.dataTask(with: url) { [weak self] d, _, _ in
            guard let self = self else { return }
            guard let d = d,
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
            // lrclib 常返回多条（翻唱/不同版本）。优先取带时间轴 syncedLyrics 的那条，
            // 其次纯文本 plainLyrics；之前只取 arr.first 经常命中一个没歌词的条目 → "好多歌显示不了歌词"。
            var picked: [String: Any]?
            for cand in arr {
                if let sy = cand["syncedLyrics"] as? String, !sy.isEmpty { picked = cand; break }
            }
            if picked == nil { picked = arr.first { ($0["plainLyrics"] as? String ?? "").isEmpty == false } }
            guard let item = picked,
                  let lrc = (item["syncedLyrics"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
                            ?? (item["plainLyrics"] as? String) else { return }
            var lines: [(Double, String)] = []
            for raw in lrc.split(separator: "\n") {
                let s = String(raw)
                if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
                    let stamp = String(s[s.index(after: s.startIndex)..<close])
                    // 兼容 [mm:ss.xx] 与 [mm:ss] 两种时间戳
                    let parts = stamp.split(separator: ":")
                    if parts.count == 2, let m = Double(parts[0]), let sec = Double(parts[1]) {
                        lines.append((m * 60 + sec, String(s[s.index(after: close)...]).trimmingCharacters(in: .whitespaces)))
                    }
                } else if !s.hasPrefix("[") && !s.isEmpty {
                    // 跳过 [ar:..]/[ti:..] 等元数据行；纯文本歌词按 4 秒一行推进
                    lines.append((Double(lines.count) * 4, s))
                }
            }
            // 按时间排序，去掉空行与重复的翻译行占位
            let cleaned = lines.filter { !$0.1.isEmpty }.sorted { $0.0 < $1.0 }
            DispatchQueue.main.async {
                // 只有仍属于当前曲目时才落地，防止慢响应把旧歌词覆盖回来
                guard self.lyricKey == key else { return }
                self.lyricLines = cleaned
                self.lyricReady = !cleaned.isEmpty
                if cleaned.isEmpty { self.musicStatus = "未找到歌词：\(self.ams.title)" }
            }
        }.resume()
    }

    private func pushLyrics(at t: TimeInterval) {
        guard !lyricLines.isEmpty else { return }
        var idx = 0
        for (i, l) in lyricLines.enumerated() where l.0 <= t { idx = i }
        let a = safeLyric(lyricLines[idx].1)
        let b = idx + 1 < lyricLines.count ? safeLyric(lyricLines[idx + 1].1) : ""
        ble.send("#LY1,\(a)")
        ble.send("#LY2,\(b)")
    }

    // 圆屏媒体键（T,M,P / T,M,N / T,M,T / T,M,V,n）
    private func onDevice(_ s: String) {
        // 【关键修复】不要因为 AMS 有歌名就跳过圆屏的切歌/暂停命令。
        // 固件 hidMediaKey() 是三选一：HID 就绪→发 HID；否则 AMS control；两者都不可用才回退发 T,M,x。
        // 所以 App 收到 T,M,x 本身就说明固件那条路没走通，App 必须兜底执行——否则
        // "固件以为 App 执行、App 以为固件执行"互相甩锅，切歌键一个都按不动。
        // 原先 `let amsDrives = ams.ready && !ams.title.isEmpty` + `if !amsDrives` 正是这个死锁。
        // 重复控制风险不存在：固件 HID 成功时根本不发 T,M,x（只走一条通道）。
        switch s {
        case "T,TPMS,ALERT":
            // 固件确认胎压危险：记录状态，供胎压页显示醒目提示（圆屏已本地鸣叫跳页）
            tpmsAlert = true
        case "T,M,P": player.skipToPreviousItem()
        case "T,M,N": player.skipToNextItem()
        case "T,M,T":
            if player.playbackState == .playing { player.pause() } else { player.play() }
        default:
            if s.hasPrefix("T,M,V,"), let v = Int(s.dropFirst(6)) {
                setSystemVolume(v)
            }
        }
    }

    /// 手机系统音量变化 → 圆屏同步。用 KVO 监听 outputVolume，覆盖物理音量键、
    /// 控制中心、耳机线控等所有系统级调节（这些都不经过本 App，之前圆屏收不到）。
    /// 圆屏固件在「本地按键抑制期」内会忽略回显，故回环不会把圆屏自己的 +/- 覆盖掉。
    private func observeSystemVolume() {
        let session = AVAudioSession.sharedInstance()
        // 不再 setCategory(.playback)+setActive：那会抢占音频会话、打断正在播放的网易云/QQ音乐，
        // 而圆屏 AMS 直读正依赖这些第三方播放器继续播放。outputVolume 的 KVO 与轮询都不需要激活本 App 会话。
        // 保险一：KVO 即时通知（前台、会话活跃时最灵敏）
        volumeObservation = session.observe(\.outputVolume, options: [.initial, .new]) { [weak self] _, change in
            guard let v = change.newValue else { return }
            let pct = Int((v * 100).rounded())
            DispatchQueue.main.async { self?.reportSystemVolumeToDevice(pct) }
        }
        // 保险二：0.5s 轮询兜底。iOS 上 KVO 在后台/会话未激活时常不触发，
        // 轮询直接读 outputVolume，覆盖所有情况（物理键/控制中心/耳机）。reportSystemVolumeToDevice 内已去重，
        // 两条路径不会重复推送；同一路也不额外增加蓝牙流量（值没变就被 guard 拦掉）。
        volumePollTimer?.invalidate()
        volumePollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            let pct = Int((AVAudioSession.sharedInstance().outputVolume * 100).rounded())
            self?.reportSystemVolumeToDevice(pct)
        }
    }

    private func reportSystemVolumeToDevice(_ pct: Int) {
        let v = max(0, min(100, pct))
        // 去重：音量未真正变化时不刷屏，也避免与 setSystemVolume 的延迟回显互相打架
        guard v != lastReportedSystemVol else { return }
        lastReportedSystemVol = v
        ble.send("#VOL,\(v)")
    }

    /// 圆屏 +/- 调系统媒体音量。圆屏发来的是「目标绝对音量 0~100」。
    /// 关键修复：不要立即把回读的旧 outputVolume 用 #VOL 发回圆屏——系统音量写入是异步的，
    /// 立即回读拿到旧值会覆盖圆屏刚加的 5，导致"只能+5-5就按不动"。延迟回读并做目标保护。
    private var lastVolTarget: Int = -1
    private func setSystemVolume(_ targetValue: Int) {
        func apply() {
            let target = max(0, min(100, targetValue))
            lastVolTarget = target
            let v = Float(target) / 100

            // 写入系统音量：持久 slider 优先，KVC 兜底（耳机同样走系统媒体音量）
            if volumeSlider == nil { setupVolumeSlider() }
            var wrote = false
            if let sl = volumeSlider {
                sl.setValue(v, animated: false)
                sl.sendActions(for: .valueChanged)
                wrote = true
            } else if let sl = MPVolumeView(frame: .zero).value(forKey: "systemVolumeSlider") as? UISlider {
                sl.setValue(v, animated: false)
                sl.sendActions(for: .valueChanged)
                wrote = true
            }
            if !wrote { setupVolumeSlider() }

            // 延迟 0.5s 等系统音量真正写入后再回读。回读若仍明显落后目标，说明写入被系统节流，
            // 此时以目标值发回圆屏（保证连续点击每一次都生效），否则用真实回读值。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                let actual = Int((AVAudioSession.sharedInstance().outputVolume * 100).rounded())
                let stale = self.lastVolTarget < 0 || abs(actual - self.lastVolTarget) > 8
                let instant = self.lastVolTarget < 0 ? actual : self.lastVolTarget
                self.ble.send("#VOL,\(stale ? instant : actual)")
            }
        }
        if Thread.isMainThread { apply() }
        else { DispatchQueue.main.async(execute: apply) }
    }

    // MARK: - 天气自动同步（定位 + 和风天气 QWeather，需配置 Key）
    func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        lastCoord = locations.last?.coordinate
        fetchWeather()
    }
    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        weatherStatus = "定位失败：\(error.localizedDescription)"
    }

    private func wmoIcon(_ c: Int) -> Int {
        switch c {
        case 0: return 0              // 晴
        case 1, 2: return 1           // 多云
        case 3: return 2              // 阴
        case 45, 48: return 7         // 雾
        case 51...57, 80, 81: return 3 // 小雨
        case 61...67, 82: return 4    // 中雨
        case 95...99: return 5        // 雷雨
        case 71...77, 85, 86: return 6 // 雪
        default: return 1
        }
    }
    private func wmoDesc(_ c: Int) -> String {
        switch wmoIcon(c) {
        case 0: return "晴"; case 1: return "多云"; case 2: return "阴"
        case 3: return "小雨"; case 4: return "中雨"; case 5: return "雷雨"
        case 6: return "雪"; default: return "雾"
        }
    }

    func fetchWeather() {
        // 圆屏天气页已换成 MotoNav 同款黑底矢量风格，数据源改为和风天气 QWeather。
        // 没配 Key 时 QWeather 会推一条提示到圆屏；有 Key 时按定位取实况+逐小时推送。
        var c: CLLocationCoordinate2D
        if let known = lastCoord {
            c = known
        } else {
            loc.requestLocation()
            c = fallbackCoord
        }
        QWeather.shared.request(coord: c)
        weatherStatus = QWeather.shared.displaySummary
        // QWeather 异步完成后同步状态到 UI
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.weatherStatus = QWeather.shared.displaySummary
        }
    }
}
