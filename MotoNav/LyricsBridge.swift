import Foundation

/// 逐句歌词：只走自建网易云媒体服务器（已彻底移除 LRCLIB，避免繁体歌词覆盖简体）。
/// All state is used on the main thread. No request is made while the toggle is off.
final class LyricsBridge {
    static let shared = LyricsBridge()
    private struct Cached { var timeline: LyricsTimeline?; var status: String; var expires: TimeInterval }
    private var cache: [String: Cached] = [:]
    private var key = "", token = UUID(), task: URLSessionDataTask?, work: DispatchWorkItem?, timer: Timer?
    private var titleRevision: UInt16 = 0, artistRevision: UInt16 = 0
    private var generation: UInt32?, playbackRevision: UInt16 = 0, clock: MediaPlaybackClock?
    private var track: LyricsTrack?, timeline: LyricsTimeline?, lastLine: String?, lyricsEnabled = false
    func update(_ metadata: AMSMetadata, force: Bool = false) {
        guard Settings.shared.musicLyrics && Settings.shared.musicHID && BleLink.shared.mediaLyricsSupported && BleLink.shared.isReady else { stop(); return }
        lyricsEnabled = true
        if generation != metadata.generation { resetTrack(); generation = metadata.generation; playbackRevision = 0; clock = nil }
        if titleRevision != metadata.values[0].revision || artistRevision != metadata.values[1].revision {
            titleRevision = metadata.values[0].revision; artistRevision = metadata.values[1].revision; lastLine = nil
        }
        if playbackRevision != metadata.values[4].revision {
            playbackRevision = metadata.values[4].revision
            clock = MediaPlaybackClock(metadata.values[4].text, now: ProcessInfo.processInfo.systemUptime)
        }
        guard metadata.ready, !metadata.title.isEmpty, !metadata.artist.isEmpty,
              !metadata.values[0].partial, !metadata.values[1].partial,
              let duration = Double(metadata.values[3].text), duration.isFinite, (1...3600).contains(duration) else {
            resetTrack(); BleLink.shared.mediaLyricsStatus = "等待完整歌曲信息"; return
        }
        let incoming = LyricsTrack(title: metadata.title, artist: metadata.artist, album: metadata.album, duration: duration)
        if incoming.key != key {
            resetTrack(); key = incoming.key; track = incoming
            BleLink.shared.mediaLyricsStatus = "正在匹配逐句歌词…"
            let current = token
            // 不再固定等 0.8 秒：AMS 完整即立刻发请求，歌词本身有缓存，
            // 多等 0.8 秒只会让每一首歌都慢半拍。
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, self.token == current else { return }
                self.fetch(incoming, token: current)
            }
            work = item; DispatchQueue.main.async(execute: item)
        }
        if force { lastLine = nil }
        if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() } }
        tick()
    }
    func stop() {
        if lyricsEnabled { resetTrack(); timer?.invalidate(); timer = nil; lyricsEnabled = false }
        generation = nil; playbackRevision = 0; clock = nil; BleLink.shared.mediaLyricsStatus = ""
    }
    /// 服务器地址变更时清空缓存，立刻用新地址重新匹配当前歌曲
    func invalidateCache() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.cache.removeAll()
            if let t = self.track { self.key = ""; self.fetch(t, token: self.token) }
        }
    }
    private func resetTrack() {
        token = UUID(); task?.cancel(); task = nil; work?.cancel(); work = nil; key = ""; track = nil; timeline = nil
        sendLine("")
    }
    /// 只请求自建媒体服务器（网易云简体逐句歌词），不再并发 LRCLIB
    private func fetch(_ track: LyricsTrack, token: UUID) {
        if let cached = cache[track.key], cached.expires > Date().timeIntervalSince1970 { apply(cached, track: track, token: token); return }
        let base = Settings.shared.mediaServerUrlInUse
        guard !base.isEmpty, let url = track.serverURL(base: base, token: Settings.shared.mediaServerTokenInUse) else {
            let result = Cached(timeline: nil, status: "未设置媒体服务器地址，无法匹配逐句歌词", expires: Date().timeIntervalSince1970 + 300)
            finish(result, track: track, token: token)
            return
        }
        BleLink.shared.mediaLyricsStatus = "正在匹配逐句歌词…"
        fetchServer(url, track: track, token: token)
    }
    private func finish(_ result: Cached, track: LyricsTrack, token: UUID) {
        guard self.token == token, self.key == track.key, self.lyricsEnabled else { return }
        if self.cache.count >= 20, let oldest = self.cache.min(by: { $0.value.expires < $1.value.expires })?.key { self.cache.removeValue(forKey: oldest) }
        self.cache[track.key] = result; self.apply(result, track: track, token: token)
    }
    /// 自建服务器返回纯 LRC 文本
    private func fetchServer(_ url: URL, track: LyricsTrack, token: UUID) {
        var request = URLRequest(url: url); request.timeoutInterval = 8
        request.setValue("MotoPeek/1.0 (iOS; synced lyrics)", forHTTPHeaderField: "User-Agent")
        task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            var result = Cached(timeline: nil, status: "服务器无响应，请检查花生壳与本机服务", expires: Date().timeIntervalSince1970 + 60)
            if error == nil, code == 200, let data = data, data.count <= 128 * 1024,
               let lrc = String(data: data, encoding: .utf8) {
                let timeline = LyricsTimeline(lrc)
                if timeline.cues.contains(where: { !$0.text.isEmpty }) {
                    result = Cached(timeline: timeline, status: "逐句歌词已就绪 · 网易云", expires: Date().timeIntervalSince1970 + 86400)
                } else {
                    result = Cached(timeline: nil, status: "网易云暂无此歌逐句歌词", expires: Date().timeIntervalSince1970 + 600)
                }
            } else if code == 404 {
                result = Cached(timeline: nil, status: "网易云未匹配到逐句歌词", expires: Date().timeIntervalSince1970 + 600)
            } else if code == 403 {
                result = Cached(timeline: nil, status: "服务器口令不对，请核对访问口令", expires: Date().timeIntervalSince1970 + 600)
            }
            let resolved = result
            DispatchQueue.main.async {
                guard let self = self, self.token == token, self.key == track.key, self.lyricsEnabled else { return }
                self.finish(resolved, track: track, token: token)
            }
        }
        task?.resume()
    }
    private func apply(_ result: Cached, track: LyricsTrack, token: UUID) {
        guard self.token == token, key == track.key, lyricsEnabled else { return }
        timeline = result.timeline; BleLink.shared.mediaLyricsStatus = result.status; tick()
    }
    private func tick() {
        guard lyricsEnabled, let track = track, let timeline = timeline, let clock = clock else { sendLine(""); return }
        sendLine(timeline.line(at: clock.position(now: ProcessInfo.processInfo.systemUptime, duration: track.duration)))
    }
    private func sendLine(_ text: String) {
        guard lastLine != text else { return }; lastLine = text
        if !text.isEmpty, let generation = generation {
            BleLink.shared.sendOnce("#LY,\(generation),\(titleRevision),\(artistRevision)")
        }
        TextImage.send(slot: 12, String(text.prefix(200)), maxW: 360, size: 22, minSize: 16)
    }
}
