import Foundation

struct LyricsTrack: Equatable {
    let title: String, artist: String, album: String
    let duration: Double
    var key: String { "\(title)\n\(artist)\n\(album)\n\(duration)" }
    var url: URL? {
        guard !title.isEmpty, !artist.isEmpty, duration.isFinite, (1...3600).contains(duration) else { return nil }
        var url = URLComponents(string: "https://lrclib.net/api/get")!
        url.queryItems = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist), URLQueryItem(name: "duration", value: String(duration))]
        if !album.isEmpty { url.queryItems?.append(URLQueryItem(name: "album_name", value: album)) }
        return url.url
    }
    /// 自建媒体服务器的歌词接口（返回纯 LRC 文本）；base 为空或信息不全时返回 nil
    func serverURL(base: String, token: String) -> URL? {
        let root = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !root.isEmpty, !title.isEmpty, !artist.isEmpty, duration.isFinite, (1...3600).contains(duration) else { return nil }
        guard var url = URLComponents(string: root + "/lyrics") else { return nil }
        var items = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "artist", value: artist),
                     URLQueryItem(name: "duration", value: String(duration))]
        if !album.isEmpty { items.append(URLQueryItem(name: "album", value: album)) }
        if !token.isEmpty { items.append(URLQueryItem(name: "tk", value: token)) }
        url.queryItems = items
        return url.url
    }
    /// 与 LRCLIB 返回的记录做匹配校验。
    /// 原实现要求歌名/歌手/专辑全部逐字相同且时长差 ≤2.1 秒，中文歌与
    /// 现场版/翻唱版几乎必然判负，导致"每首都能匹配到"变成"偶尔能"。
    /// 现改为：歌名必须相同（去掉括号备注等修饰），歌手/专辑放宽为包含关系，
    /// 时长差放宽到 4 秒；只要有一路命中即认为匹配成功。
    func matches(title: String, artist: String, album: String, duration: Double) -> Bool {
        func normalized(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        }
        /// 去掉 (Live)、【 remix 】、feat. 等修饰后比较
        func core(_ text: String) -> String {
            var s = text
            for token in ["(", "（", "[", "【", "《"] {
                if let r = s.range(of: token) { s = String(s[s.startIndex..<r.lowerBound]) }
            }
            return normalized(s)
        }
        guard duration.isFinite, abs(self.duration - duration) <= 4.0 else { return false }
        let myTitle = normalized(self.title), otherTitle = normalized(title)
        let myCore = core(self.title), otherCore = core(title)
        let titleHit = myTitle == otherTitle || myCore == otherCore
            || (myCore.count >= 2 && otherCore.count >= 2 && (myCore.hasPrefix(otherCore) || otherCore.hasPrefix(myCore)))
        guard titleHit else { return false }
        let myArtist = normalized(self.artist), otherArtist = normalized(artist)
        let artistHit = myArtist.isEmpty || otherArtist.isEmpty || myArtist == otherArtist
            || myArtist.contains(otherArtist) || otherArtist.contains(myArtist)
        let myAlbum = normalized(self.album), otherAlbum = normalized(album)
        let albumHit = myAlbum.isEmpty || otherAlbum.isEmpty || myAlbum == otherAlbum
            || myAlbum.contains(otherAlbum) || otherAlbum.contains(myAlbum)
        return artistHit && albumHit
    }
}

struct MediaPlaybackClock {
    let state: Int, rate: Double, elapsed: Double, anchor: TimeInterval
    init?(_ text: String, now: TimeInterval) {
        let p = text.split(separator: ",", omittingEmptySubsequences: false)
        guard p.count == 3, let state = Int(p[0]), (0...3).contains(state), let rate = Double(p[1]), rate.isFinite,
              let elapsed = Double(p[2]), elapsed.isFinite, elapsed >= 0 else { return nil }
        self.state = state; self.rate = rate; self.elapsed = elapsed; anchor = now
    }
    func position(now: TimeInterval, duration: Double) -> Double {
        // Paused clocks stay fixed even if the player supplied an old non-zero rate.
        let movement = state == 0 ? 0 : rate * max(0, now - anchor)
        return min(max(0, elapsed + movement), max(0, duration))
    }
}

struct LyricsTimeline {
    struct Cue: Equatable { let time: Double; let text: String }
    let cues: [Cue]
    init(_ lrc: String) {
        guard lrc.utf8.count <= 128 * 1024 else { cues = []; return }
        let stamp = try! NSRegularExpression(pattern: #"^\[(\d{1,3}):([0-5]\d)(?:[.:](\d{1,3}))?\]"#)
        let offsetTag = try! NSRegularExpression(pattern: #"\[offset:([+-]?\d+)\]"#, options: .caseInsensitive)
        var offset: Double = 0
        if let m = offsetTag.firstMatch(in: lrc, range: NSRange(lrc.startIndex..., in: lrc)),
           let r = Range(m.range(at: 1), in: lrc), let milliseconds = Double(lrc[r]), abs(milliseconds) <= 300_000 { offset = milliseconds / 1000 }
        var lines: [(Double, Int, String)] = []
        for (order, raw) in lrc.components(separatedBy: .newlines).prefix(3000).enumerated() {
            var line = raw.trimmingCharacters(in: .whitespaces); var times: [Double] = []
            while let m = stamp.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), times.count < 32 {
                let ns = line as NSString
                let minutes = Double(ns.substring(with: m.range(at: 1)))!, seconds = Double(ns.substring(with: m.range(at: 2)))!
                var fraction = 0.0
                if m.range(at: 3).location != NSNotFound { let digits = ns.substring(with: m.range(at: 3)); fraction = Double(digits)! / pow(10, Double(digits.count)) }
                times.append(max(0, minutes * 60 + seconds + fraction + offset))
                line = ns.substring(from: m.range.length)
            }
            let text = String(line.trimmingCharacters(in: .whitespaces).prefix(400))
            for time in times { lines.append((time, order, text)) }
        }
        lines.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        var merged: [Cue] = []
        for (time, _, text) in lines {
            if let last = merged.last, last.time == time {
                if !text.isEmpty && !last.text.components(separatedBy: " / ").contains(text) {
                    merged[merged.count - 1] = Cue(time: time, text: last.text.isEmpty ? text : last.text + " / " + text)
                }
            } else { merged.append(Cue(time: time, text: text)) }
        }
        cues = merged
    }
    func line(at seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        var low = 0, high = cues.count
        while low < high { let mid = (low + high) / 2; if cues[mid].time <= seconds { low = mid + 1 } else { high = mid } }
        return low > 0 ? cues[low - 1].text : ""
    }
}
