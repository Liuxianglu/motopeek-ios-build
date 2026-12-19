import Foundation

// ============================================================================
// 高德 App 分享路线导入：从分享链接解析出起终点 + shareParam，请求高德还原接口
// 拿到真实坐标折线（驾车/摩托/骑行）。移植自官方 MotoNav AmapShare.swift 的精简版。
// 解析出的路线交给 RoutePlanner 作为「途经点路线」重新算路或轨迹播放。
// ============================================================================

enum ShareError: LocalizedError {
    case invalid(String)
    case noRoute
    var errorDescription: String? {
        switch self {
        case .invalid(let s): return s
        case .noRoute: return "无法从分享链接还原路线"
        }
    }
}

struct SharedRoute {
    let startName: String, startLat: Double, startLng: Double
    let endName: String, endLat: Double, endLng: Double
    let points: [(lat: Double, lng: Double)]
    let distance: Int
    let timeS: Int
    let lights: Int
    let kind: String              // 驾车 / 摩托车 / 自行车
}

/// 分享链接里解析出的中间信息（起终点 + 还原所需的 shareParam）
private struct ShareInfo {
    let sLat: Double, sLng: Double, sName: String
    let eLat: Double, eLng: Double, eName: String
    let share: String
    let mode: String
    let pathIdx: Int
}

enum AmapShare {
    private static let ua = "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"

    // MARK: - URL 解析
    /// 从一段文字（URL 或分享文案）里找高德路线分享信息。支持多层跳转与编码。
    static func resolve(_ text: String) async -> SharedRoute? {
        // 分享文案常含中文说明，先抽出其中的高德链接再解析
        var candidate = extractAmapURL(text) ?? text
        var seen = Set<String>()
        for _ in 0..<10 {
            if !seen.insert(candidate).inserted { return nil }
            // 先从当前文本解析分享信息；拿到就还原路线（或直接返回直链起终点）
            if let info = parseInfo(candidate) {
                if let route = await restoreShare(info) { return route }
                // share 为空的直链：只有起终点，让调用方按起终点算路
                if info.share.isEmpty {
                    return SharedRoute(startName: info.sName, startLat: info.sLat, startLng: info.sLng,
                                       endName: info.eName, endLat: info.eLat, endLng: info.eLng,
                                       points: [], distance: 0, timeS: 0, lights: 0,
                                       kind: info.mode.isEmpty ? "驾车" : info.mode)
                }
            }
            // 跟随跳转：取 Location 头，或网页里的高德链接
            guard let (body, next) = await fetch(candidate), let n = next else { return nil }
            candidate = n
            // 网页正文里可能直接带分享参数
            if let info = parseInfo(body), let route = await restoreShare(info) { return route }
        }
        return nil
    }

    /// 判断一段文字里是否含高德分享链接（用于粘贴框快速判断）
    static func looksLikeShare(_ text: String?) -> Bool {
        guard let t = text, !t.isEmpty else { return false }
        return t.contains("amap.com") || t.contains("amapuri://") || t.contains("androidamap://")
    }

    /// 从分享文案里抽出第一条高德链接（文案常含中文与说明文字）
    private static func extractAmapURL(_ raw: String) -> String? {
        let patterns = [
            #"(?:https?:)?//[A-Za-z0-9.-]*amap\.com/[^\s"'<>，。；、）】]+"#,
            #"amapuri://[^\s"'<>，。；、）】]+"#,
            #"androidamap://[^\s"'<>，。；、）】]+"#
        ]
        for p in patterns {
            if let u = first(p, raw) {
                return u.hasPrefix("//") ? "https:" + u : u
            }
        }
        return nil
    }

    /// 查询参数字典：URLComponents 对中文 URL 可能失败，失败时手动解析兜底
    private static func queryDict(_ s: String) -> [String: String] {
        var d: [String: String] = [:]
        if let items = URLComponents(string: s)?.queryItems {
            for item in items { d[item.name] = item.value }
            if !d.isEmpty { return d }
        }
        for part in s.components(separatedBy: "?").dropFirst() {
            for kv in part.components(separatedBy: "&") {
                let p = kv.components(separatedBy: "=")
                if p.count >= 2 { d[p[0]] = p.dropFirst().joined(separator: "=") }
            }
        }
        return d
    }

    /// 出行方式：优先看 URL 路径/参数，其次用调用方给的兜底值
    private static func shareMode(_ s: String, fallback: String = "") -> String {
        let l = s.lowercased()
        // 摩托：路径 motor / motormap，参数 t=11、type=11、rideType=moto、mode=moto
        if l.contains("/motor") || l.contains("motormap") || l.contains("ridetype=moto")
            || l.contains("mode=moto") || l.contains("t=11") || l.contains("type=11")
            || fallback == "摩托车" { return "摩托车" }
        // 骑行：路径 ride / bike，参数 rideType=bike、mode=ride
        if l.contains("/ride") || l.contains("bikeroute") || l.contains("ridetype=bike")
            || l.contains("mode=ride") || l.contains("mode=bike") { return "自行车" }
        // 驾车：路径 driving / carmap，参数 mode=car
        if l.contains("/driving") || l.contains("carmap") || l.contains("mode=car") { return "驾车" }
        return fallback
    }

    /// 扁平参数：slat/slon/dlat/dlon + sname/dname，或 from/to（经度,纬度,名称）
    /// 覆盖 amapuri://、m.amap.com/navigation/*、uri.amap.com/navigation 三种高德链接
    private static func flatParams(_ s: String) -> ShareInfo? {
        let q = queryDict(s)
        var sLat: Double?, sLng: Double?, eLat: Double?, eLng: Double?
        var sName = "分享起点", eName = "分享目的地"
        if let a = q["slat"].flatMap(Double.init), let b = q["slon"].flatMap(Double.init),
           let c = q["dlat"].flatMap(Double.init), let d = q["dlon"].flatMap(Double.init) {
            sLat = a; sLng = b; eLat = c; eLng = d
            sName = q["sname"].map(fullDecode) ?? sName
            eName = q["dname"].map(fullDecode) ?? eName
        } else if let f = q["from"].flatMap({ lngLatName(fullDecode($0)) }),
                  let t = q["to"].flatMap({ lngLatName(fullDecode($0)) }) {
            sLat = f.0; sLng = f.1; sName = f.2
            eLat = t.0; eLng = t.1; eName = t.2
        }
        guard let sLat = sLat, let sLng = sLng, let eLat = eLat, let eLng = eLng else { return nil }
        // 精确读 query 参数判断车型，避免字符串包含误判（如 dlat=11 被当成 t=11）
        let tVal = (q["t"] ?? q["type"] ?? "").lowercased()
        let rideVal = (q["rideType"] ?? q["mode"] ?? "").lowercased()
        var mode = shareMode(s)
        if mode.isEmpty {
            if tVal == "11" || rideVal.contains("moto") { mode = "摩托车" }
            else if rideVal.contains("ride") || rideVal.contains("bike") { mode = "自行车" }
            else if rideVal == "car" { mode = "驾车" }
        }
        return ShareInfo(sLat: sLat, sLng: sLng, sName: sName,
                         eLat: eLat, eLng: eLng, eName: eName,
                         share: q["shareParam"].map(fullDecode) ?? "",
                         mode: mode,
                         pathIdx: Int(q["pathIdx"] ?? q["idx"] ?? "") ?? 0)
    }

    private static func parseInfo(_ raw: String) -> ShareInfo? {
        var s = raw
        for _ in 0..<6 {
            if let u = extractAmapURL(s) { s = u }

            // 1) 扁平坐标参数（覆盖高德 App「复制链接」生成的网页链接与原生 URI）
            if let info = flatParams(s) { return info }

            // 2) __r= / &r= 老格式：起点纬,经,名,终点纬,经,名,?,类型,第几条,,,,加密参数
            for m in matches(#"(?:__r|[?&]r)=([^&"'\\s<>]+)"#, s) {
                let f = m[1].components(separatedBy: ",")
                guard f.count >= 6,
                      let sLat = Double(fullDecode(f[0])), let sLng = Double(fullDecode(f[1])),
                      let eLat = Double(fullDecode(f[3])), let eLng = Double(fullDecode(f[4])) else { continue }
                let share = f.count > 12 ? fullDecode(f[12]) : ""
                let mode = shareMode(s, fallback: f.count > 7 && fullDecode(f[7]) == "11" ? "摩托车" : "")
                return ShareInfo(sLat: sLat, sLng: sLng, sName: f.count > 2 ? fullDecode(f[2]) : "分享起点",
                                 eLat: eLat, eLng: eLng, eName: f.count > 5 ? fullDecode(f[5]) : "分享目的地",
                                 share: share, mode: mode,
                                 pathIdx: f.count > 8 ? (Int(fullDecode(f[8])) ?? 0) : 0)
            }

            // 3) shareParam= + saddr/daddr
            if let sp = first(#"shareParam=([^&"'\\s,<>]+)"#, s, group: 1) {
                let a = first(#"saddr=([^&"'\\s<>]+)"#, s, group: 1).flatMap({ lngLatName(fullDecode($0)) })
                let b = first(#"daddr=([^&"'\\s<>]+)"#, s, group: 1).flatMap({ lngLatName(fullDecode($0)) })
                if let a = a, let b = b {
                    return ShareInfo(sLat: a.0, sLng: a.1, sName: a.2,
                                     eLat: b.0, eLng: b.1, eName: b.2,
                                     share: fullDecode(sp), mode: shareMode(s), pathIdx: 0)
                }
            }

            let d = s.removingPercentEncoding ?? s
            if d == s { break }
            s = d
        }
        return nil
    }

    /// 请求高德还原接口，拿到真实坐标
    private static func restoreShare(_ info: ShareInfo) async -> SharedRoute? {
        guard !info.share.isEmpty else { return nil }
        let api: String
        let m = info.mode.lowercased()
        if m.contains("moto") || m.contains("摩托") {
            api = "https://m.amap.com/service/navigation/motor"
        } else if m.contains("ride") || m.contains("bike") || m.contains("自行车") {
            api = "https://m.amap.com/service/navigation/ride.json"
        } else {
            api = "https://m.amap.com/service/navigation/driving.json"
        }
        var comp = URLComponents(string: api)!
        comp.queryItems = [.init(name: "shareParam", value: info.share),
                           .init(name: "uuid", value: UUID().uuidString)]
        guard let url = comp.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.amap.com/", forHTTPHeaderField: "Referer")
        guard let (bytes, _) = try? await URLSession.shared.data(for: req),
              let json = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              int(json["code"]) == 1,
              let data = json["data"] as? [String: Any],
              let paths = data["paths"] as? [[String: Any]], !paths.isEmpty else { return nil }
        let p = paths[min(info.pathIdx, paths.count - 1)]
        var pts: [(lat: Double, lng: Double)] = []
        for c in p["coords"] as? [[String: Any]] ?? [] {
            guard let lat = num(c["lat"]), let lng = num(c["lon"]) else { continue }
            pts.append((lat, lng))
        }
        guard pts.count >= 2 else { return nil }
        let lights = int(p["traffic_lights"] ?? p["trafficlights"])
        let kind = (m.contains("moto") || m.contains("摩托")) ? "摩托车"
                 : (m.contains("ride") || m.contains("bike") || m.contains("自行车")) ? "自行车" : "驾车"
        return SharedRoute(startName: info.sName, startLat: info.sLat, startLng: info.sLng,
                           endName: info.eName, endLat: info.eLat, endLng: info.eLng,
                           points: pts, distance: int(p["distance"]), timeS: int(p["travel_time"] ?? p["drivetime"]),
                           lights: lights, kind: kind)
    }

    // MARK: - 取网页（跟随跳转）
    private static func fetch(_ urlStr: String) async -> (String, String?)? {
        let u = urlStr.hasPrefix("http://") ? "https://" + urlStr.dropFirst(7) : urlStr
        guard let url = URL(string: u), url.scheme == "https" else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        // 不跟随跳转，自己解析 Location
        let delegate = NoRedirect()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, resp) = try? await session.data(for: req) else { return nil }
        let http = resp as? HTTPURLResponse
        let loc = http?.allHeaderFields["Location"] as? String
            ?? http?.allHeaderFields["location"] as? String
        let body = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) ?? ""
        let next: String?
        if let loc = loc {
            next = URL(string: loc, relativeTo: url)?.absoluteString ?? loc
        } else {
            next = extractAmapURL(body)
        }
        return (body, next)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: - 小工具
    private static func matches(_ pattern: String, _ s: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { i in
                let r = m.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
        }
    }
    private static func first(_ pattern: String, _ s: String, group: Int = 0) -> String? {
        matches(pattern, s).first.map { $0[group] }
    }
    private static func fullDecode(_ s: String) -> String {
        var t = s
        for _ in 0..<4 { let d = t.removingPercentEncoding ?? t; if d == t { return t }; t = d }
        return t
    }
    /// saddr / daddr 格式："经度,纬度,名称"
    private static func lngLatName(_ s: String) -> (Double, Double, String)? {
        let f = s.components(separatedBy: ",")
        guard f.count >= 2, let lng = Double(f[0]), let lat = Double(f[1]) else { return nil }
        return (lat, lng, f.count > 2 ? f[2] : "")
    }
    private static func num(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }
    private static func int(_ v: Any?) -> Int { num(v).map(Int.init) ?? 0 }
}
