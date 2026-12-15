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

    // MARK: - AMS 零操作音乐同步（圆屏读 iPhone 正在播放 → 本 App 补封面/歌词）
    private func onAmsFrame(_ d: Data) {
        let changed = ams.receive(d)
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
            if key != amsKey || changed {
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
        let a = lyricLines[idx].1
        let b = idx + 1 < lyricLines.count ? lyricLines[idx + 1].1 : ""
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
                  let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
                  let first = arr.first,
                  let lrc = (first["syncedLyrics"] as? String) ?? (first["plainLyrics"] as? String) else { return }
            var lines: [(Double, String)] = []
            for raw in lrc.split(separator: "\n") {
                let s = String(raw)
                if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
                    let stamp = String(s[s.index(after: s.startIndex)..<close])
                    let parts = stamp.split(separator: ":")
                    if parts.count == 2, let m = Double(parts[0]), let sec = Double(parts[1]) {
                        lines.append((m * 60 + sec, String(s[s.index(after: close)...]).trimmingCharacters(in: .whitespaces)))
                    }
                } else if !s.isEmpty {
                    lines.append((Double(lines.count) * 4, s))
                }
            }
            let cleaned = lines.filter { !$0.1.isEmpty }
            DispatchQueue.main.async {
                // 只有仍属于当前曲目时才落地，防止慢响应把旧歌词覆盖回来
                guard self.lyricKey == key else { return }
                self.lyricLines = cleaned
                self.lyricReady = !cleaned.isEmpty
            }
        }.resume()
    }

    private func pushLyrics(at t: TimeInterval) {
        guard !lyricLines.isEmpty else { return }
        var idx = 0
        for (i, l) in lyricLines.enumerated() where l.0 <= t { idx = i }
        let a = lyricLines[idx].1
        let b = idx + 1 < lyricLines.count ? lyricLines[idx + 1].1 : ""
        ble.send("#LY1,\(a)")
        ble.send("#LY2,\(b)")
    }

    // 圆屏媒体键（T,M,P / T,M,N / T,M,T / T,M,V,n）
    private func onDevice(_ s: String) {
        // AMS 模式下圆屏已直接经 HID/AMS 控制当前播放器，App 不重复转发切歌/暂停
        let amsDrives = ams.ready && !ams.title.isEmpty
        switch s {
        case "T,TPMS,ALERT":
            // 固件确认胎压危险：记录状态，供胎压页显示醒目提示（圆屏已本地鸣叫跳页）
            tpmsAlert = true
        case "T,M,P": if !amsDrives { player.skipToPreviousItem() }
        case "T,M,N": if !amsDrives { player.skipToNextItem() }
        case "T,M,T":
            if !amsDrives {
                if player.playbackState == .playing { player.pause() } else { player.play() }
            }
        default:
            if s.hasPrefix("T,M,V,"), let v = Int(s.dropFirst(6)) {
                setSystemVolume(v)
            }
        }
    }

    /// 圆屏 +/- 调系统媒体音量。用持久 slider； headphones 同样走系统媒体音量。
    private func setSystemVolume(_ value: Int) {
        let v = Float(max(0, min(100, value))) / 100
        func apply() {
            if volumeSlider == nil { setupVolumeSlider() }
            if let sl = volumeSlider {
                sl.setValue(v, animated: false)
                sl.sendActions(for: .valueChanged)   // 确保 MPVolumeView 真正写入系统音量
            } else {
                // 兜底：KVC 取系统滑块（部分 iOS 版本 subviews 里拿不到时）
                let vv = MPVolumeView(frame: .zero)
                if let sl = vv.value(forKey: "systemVolumeSlider") as? UISlider {
                    sl.setValue(v, animated: false)
                    sl.sendActions(for: .valueChanged)
                }
            }
            // 回读真实音量给圆屏，保证显示与实际一致
            let actual = Int((AVAudioSession.sharedInstance().outputVolume) * 100)
            ble.send("#VOL,\(actual)")
        }
        if Thread.isMainThread { apply() }
        else { DispatchQueue.main.async(execute: apply) }
    }

    // MARK: - 天气自动同步（定位 + Open-Meteo，免 Key）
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
        // 没有定位结果时先重新请求定位，同时用兜底坐标拉一次，避免按钮点了没反应
        var c: CLLocationCoordinate2D
        if let known = lastCoord {
            c = known
        } else {
            loc.requestLocation()
            c = fallbackCoord
            weatherStatus = "定位中，先用默认城市天气"
        }
        let u = "https://api.open-meteo.com/v1/forecast?latitude=\(c.latitude)&longitude=\(c.longitude)"
            + "&current=temperature_2m,relative_humidity_2m,weather_code"
            + "&hourly=temperature_2m,weather_code&daily=temperature_2m_max,temperature_2m_min"
            + "&forecast_days=2&timezone=auto"
        guard let url = URL(string: u) else { return }
        URLSession.shared.dataTask(with: url) { [weak self] d, _, e in
            guard let self, let d,
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let cur = j["current"] as? [String: Any],
                  let daily = j["daily"] as? [String: Any],
                  let hourly = j["hourly"] as? [String: Any] else {
                DispatchQueue.main.async { self?.weatherStatus = "天气获取失败" }
                return
            }
            let temp = Int((cur["temperature_2m"] as? Double ?? 0).rounded())
            let rh = Int(cur["relative_humidity_2m"] as? Double ?? 0)
            let code = Int(cur["weather_code"] as? Double ?? 0)
            let hi = Int((daily["temperature_2m_max"] as? [Double])?.first?.rounded() ?? Double(temp))
            let lo = Int((daily["temperature_2m_min"] as? [Double])?.first?.rounded() ?? Double(temp))
            let temps = (hourly["temperature_2m"] as? [Double] ?? []).prefix(6).map { Int($0.rounded()) }
            DispatchQueue.main.async {
                self.weatherStatus = "自动同步：\(temp)° \(self.wmoDesc(code))"
                self.ble.send("#WX,当前位置,\(self.wmoDesc(code)),\(temp),\(hi),\(lo),\(rh),\(self.wmoIcon(code))")
                if !temps.isEmpty { self.ble.send("#WXF,1," + temps.map(String.init).joined(separator: ",")) }
            }
        }.resume()
    }
}
