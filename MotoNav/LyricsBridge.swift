import Foundation

/// Optional third-party lyrics, independent of HID controls and AMS metadata.
/// All state is used on the main thread. No request is made while the toggle is off.
final class LyricsBridge {
    static let shared = LyricsBridge()
    private struct Record: Decodable {
        let trackName: String, artistName: String, albumName: String?, duration: Double
        let instrumental: Bool?, syncedLyrics: String?
    }
    private struct Cached { var timeline: LyricsTimeline?; var status: String; var expires: TimeInterval }
    private var cache: [String: Cached] = [:]
    private var key = "", token = UUID(), task: URLSessionDataTask?, work: DispatchWorkItem?, timer: Timer?
    /// 并行竞速用：服务器与 LRCLIB 各自一个请求，先到先用
    private var serverTask: URLSessionDataTask?
    private var lrclibTask: URLSessionDataTask?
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
        serverTask?.cancel(); serverTask = nil; lrclibTask?.cancel(); lrclibTask = nil
        sendLine("")
    }
    /// 服务器与 LRCLIB 并行发起，谁先拿到有效歌词就用谁（原来要串行等服务器超时才回退）。
    private func fetch(_ track: LyricsTrack, token: UUID) {
        if let cached = cache[track.key], cached.expires > Date().timeIntervalSince1970 { apply(cached, track: track, token: token); return }
        let base = Settings.shared.mediaServerUrlInUse
        var started = false
        if !base.isEmpty, let url = track.serverURL(base: base, token: Settings.shared.mediaServerTokenInUse) {
            fetchServer(url, track: track, token: token); started = true
        }
        // LRCLIB 同时发：中文歌命中率一般，但服务器没配或查不到时它是唯一来源
        fetchLRCLIB(track, token: token)
        if !started { BleLink.shared.mediaLyricsStatus = "正在匹配逐句歌词…" }
    }
    private func finish(_ result: Cached, track: LyricsTrack, token: UUID) {
        guard self.token == token, self.key == track.key, self.lyricsEnabled else { return }
        if self.cache.count >= 20, let oldest = self.cache.min(by: { $0.value.expires < $1.value.expires })?.key { self.cache.removeValue(forKey: oldest) }
        self.cache[track.key] = result; self.apply(result, track: track, token: token)
    }
    /// 自建服务器返回纯 LRC 文本
    private func fetchServer(_ url: URL, track: LyricsTrack, token: UUID) {
        var request = URLRequest(url: url); request.timeoutInterval = 6
        request.setValue("MotoPeek/1.0 (iOS; synced lyrics)", forHTTPHeaderField: "User-Agent")
        serverTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error == nil, code == 200, let data = data, data.count <= 128 * 1024,
               let lrc = String(data: data, encoding: .utf8) {
                let timeline = LyricsTimeline(lrc)
                if timeline.cues.contains(where: { !$0.text.isEmpty }) {
                    let result = Cached(timeline: timeline, status: "逐句歌词已就绪 · 媒体服务器", expires: Date().timeIntervalSince1970 + 86400)
                    DispatchQueue.main.async {
                        guard let self = self, self.token == token, self.key == track.key, self.lyricsEnabled else { return }
                        // 已经拿到歌词就别再让 LRCLIB 的结果覆盖
                        if self.timeline == nil { self.finish(result, track: track, token: token) }
                    }
                    return
                }
            }
            // 服务器没匹配到：LRCLIB 那条路已经在并行跑了，这里不做事
            DispatchQueue.main.async { _ = error }
        }
        serverTask?.resume()
    }
    private func fetchLRCLIB(_ track: LyricsTrack, token: UUID) {
        guard let url = track.url else { return }
        var request = URLRequest(url: url); request.timeoutInterval = 8
        request.setValue("MotoPeek/1.0 (iOS; optional synced lyrics)", forHTTPHeaderField: "User-Agent")
        lrclibTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            var result = Cached(timeline: nil, status: "歌词服务暂不可用，保留歌名和歌手", expires: Date().timeIntervalSince1970 + 60)
            if (response as? HTTPURLResponse)?.statusCode == 404 { result.status = "未找到匹配的逐句歌词"; result.expires += 540 }
            else if error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data = data, data.count <= 128 * 1024,
                    let record = try? JSONDecoder().decode(Record.self, from: data),
                    track.matches(title: record.trackName, artist: record.artistName, album: record.albumName ?? "", duration: record.duration) {
                if record.instrumental == true { result.status = "纯音乐，没有歌词" }
                else if let lrc = record.syncedLyrics {
                    let timeline = LyricsTimeline(lrc)
                    if timeline.cues.contains(where: { !$0.text.isEmpty }) { result = Cached(timeline: timeline, status: "逐句歌词已就绪 · LRCLIB", expires: Date().timeIntervalSince1970 + 86400) }
                    else { result.status = "此歌曲暂无逐句歌词" }
                } else { result.status = "此歌曲暂无逐句歌词" }
                if result.timeline == nil { result.expires += 540 }
            }
            let resolved = result
            DispatchQueue.main.async {
                guard let self = self, self.token == token, self.key == track.key, self.lyricsEnabled else { return }
                // 服务器已经拿到歌词时，LRCLIB 只更新状态文案，不覆盖内容
                if self.timeline == nil {
                    self.finish(resolved, track: track, token: token)
                } else if resolved.timeline != nil {
                    self.finish(resolved, track: track, token: token)
                }
            }
        }
        lrclibTask?.resume()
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
