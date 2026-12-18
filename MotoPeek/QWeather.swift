import Foundation
import CoreLocation
import SwiftUI

// ============================================================================
// 和风天气 QWeather —— 照抄自 MotoNav（Weather.swift / QWeatherForecast.swift）
// 数据经蓝牙推送到圆屏：MotoNav 同款黑底矢量天气页 + 逐小时预报。
// 中文地名/天气/风湿度：MotoPeek 固件用本地 cjkText 字库显示，故直接传字符串
// （MotoNav 原版用图片槽位 drawTextImg，本工程无该机制，改用字符串，效果一致）。
// KEY 只存在本机 UserDefaults。申请：developer.qweather.com
// ============================================================================

/// QWeather 逐小时预报解析（照抄 MotoNav QWeatherForecast）
enum QWeatherForecast {
    struct Hour {
        let hour: Int, icon: Int, temperature: Int, probability: Int
    }
    static func timestamp(_ raw: String) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = text.replacingOccurrences(
            of: #"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})(Z|[+-]\d{2}:\d{2})$"#,
            with: "$1:00$2", options: .regularExpression)
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: normalized) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: normalized)
    }
    static func parse(_ response: [String: Any]?, now: Date = Date(), timeZone: TimeZone = .current,
                      icon: (String, Bool) -> Int) -> [Hour] {
        guard let values = response?["hours"] as? [[String: Any]] else { return [] }
        var valid: [(Date, Hour)] = []
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        for item in values {
            guard let date = timestamp(item["forecastTime"] as? String ?? ""), date > now else { continue }
            let temperature = item["temperature"] as? [String: Any] ?? [:]
            let t = (temperature["value"] as? NSNumber)?.doubleValue ?? Double(temperature["value"] as? String ?? "")
            guard let t = t, t.isFinite, (-100...70).contains(t) else { continue }
            let hour = calendar.component(.hour, from: date)
            let precipitation = item["precipitation"] as? [String: Any] ?? [:]
            let p = (precipitation["probability"] as? NSNumber)?.doubleValue ?? Double(precipitation["probability"] as? String ?? "")
            let prob = (p != nil && p!.isFinite && (0...1).contains(p!)) ? Int((p! * 100).rounded()) : -1
            let text = (item["condition"] as? [String: Any])?["text"] as? String ?? ""
            valid.append((date, Hour(hour: hour, icon: icon(text, hour < 6 || hour >= 19), temperature: Int(t.rounded()), probability: prob)))
        }
        var seen = Set<Date>()
        return valid.sorted { $0.0 < $1.0 }.filter { seen.insert($0.0).inserted }.prefix(6).map { $0.1 }
    }
}

enum QWeatherRequestError: LocalizedError {
    case http(Int), service(String), invalidData
    var errorDescription: String? {
        switch self {
        case .http(let s): return s == 401 || s == 403 ? "HTTP \(s)，请检查 Key 和服务权限" : s == 429 ? "HTTP 429，请求额度受限" : "HTTP \(s)"
        case .service(let c): return "和风服务状态 \(c)"
        case .invalidData: return "接口数据格式无效"
        }
    }
}

/// 禁止重定向，避免账号凭证被转发到其它主机（照抄 MotoNav）
final class QWeatherHTTP: NSObject, URLSessionTaskDelegate {
    static let shared = QWeatherHTTP()
    private lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    static func get(host: String, key: String, path: String) async throws -> [String: Any] {
        guard let url = URL(string: "https://\(host)\(path)") else { throw QWeatherRequestError.invalidData }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(key, forHTTPHeaderField: "X-QW-Api-Key")
        let (data, response) = try await shared.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw QWeatherRequestError.http(status) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw QWeatherRequestError.invalidData }
        if let code = json["code"], String(describing: code) != "200" {
            let safe = String(describing: code).filter { $0.isNumber }.prefix(8)
            throw QWeatherRequestError.service(safe.isEmpty ? "未知" : String(safe))
        }
        return json
    }
}

/// 和风天气服务：取实况 + 逐小时，推送给圆屏。
final class QWeather: ObservableObject {
    static let shared = QWeather()

    @Published var info = "在圆屏切换到天气页查询"
    var host: String { UserDefaults.standard.string(forKey: "qw_host") ?? "" }
    var key: String { UserDefaults.standard.string(forKey: "qw_key") ?? "" }
    var configured: Bool { !host.isEmpty && !key.isEmpty }

    private var generation = 0
    private var busy = false
    private var lastAt = Date.distantPast
    private let cacheLifetime: TimeInterval = 600
    private var retryAt = Date.distantPast
    private let geocoder = CLGeocoder()
    private let ble = BleLink.shared

    var displaySummary: String {
        if info.contains("失败") || info.contains("HTTP") || info.contains("Error") || info.contains("无效") { return info }
        return String(info.split(separator: "；", maxSplits: 1).first ?? "")
    }

    func save(host: String, key: String) throws {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard normalized.range(of: #"^[a-z0-9-]+(?:\.[a-z0-9-]+)*\.qweatherapi\.com$"#, options: .regularExpression) != nil,
              !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else {
            throw NSError(domain: "QWeather", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "请填写 xxxx.qweatherapi.com API Host 和有效 API Key"])
        }
        UserDefaults.standard.set(normalized, forKey: "qw_host")
        UserDefaults.standard.set(key, forKey: "qw_key")
        generation += 1; busy = false; lastAt = .distantPast; retryAt = .distantPast
        info = "天气配置已保存"
    }

    /// force=强制刷新；否则 10 分钟内命中缓存直接重推。
    func request(force: Bool = false, coord: CLLocationCoordinate2D? = nil) {
        guard configured else {
            info = "请先在圆屏状态里配置天气 Key"
            ble.send("#WX,未配置Key,请先配置天气,0,0,0,0,2,")
            return
        }
        if !force && Date().timeIntervalSince(lastAt) < cacheLifetime && lastAt != .distantPast { return }
        guard !busy, Date() >= retryAt else { return }
        let loc: CLLocation
        if let c = coord {
            loc = CLLocation(latitude: c.latitude, longitude: c.longitude)
        } else if let known = CLLocationManager().location, abs(known.timestamp.timeIntervalSinceNow) < 120, known.horizontalAccuracy >= 0 {
            loc = known
        } else {
            info = "等待手机定位，请稍后重试"
            return
        }
        busy = true; info = "正在查天气…"
        generation += 1
        let id = generation, h = host, k = key
        geocoder.reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "zh_CN")) { [weak self] marks, _ in
            DispatchQueue.main.async {
                guard let self = self, self.generation == id else { return }
                let p = marks?.first
                let place = p?.subLocality ?? p?.locality ?? p?.administrativeArea ?? "当前位置"
                Task { await self.fetch(loc, place: place, host: h, key: k, id: id) }
            }
        }
    }

    @MainActor private func fetch(_ loc: CLLocation, place: String, host: String, key: String, id: Int) async {
        let point = String(format: "%.2f/%.2f", locale: Locale(identifier: "en_US_POSIX"), loc.coordinate.latitude, loc.coordinate.longitude)
        let location = String(format: "%.2f%%2C%.2f", locale: Locale(identifier: "en_US_POSIX"), loc.coordinate.longitude, loc.coordinate.latitude)
        // 实况 + 逐小时 + 分钟降水 + 空气 + 预警（MotoNav 同款三页数据）
        let paths = ["/weather/v1/current/\(point)?lang=zh&localTime=true",
                     "/weather/v1/hourly/\(point)?hours=6&lang=zh&localTime=true",
                     "/v7/minutely/5m?location=\(location)&lang=zh",
                     "/airquality/v1/current/\(point)?lang=zh",
                     "/weatheralert/v1/current/\(point)?lang=zh&localTime=true"]
        var results: [[String: Any]?] = []
        for path in paths {
            do {
                let json = try await QWeatherHTTP.get(host: host, key: key, path: path)
                guard generation == id else { return }
                results.append(json)
            } catch {
                // 扩展接口（降水/空气/预警）失败不阻断主天气：补 nil 继续
                // 实况(0)/逐小时(1) 失败才整体失败。
                guard generation == id else { return }
                if results.count < 2 {
                    busy = false; retryAt = Date().addingTimeInterval(30)
                    info = "天气获取失败：\(error.localizedDescription)"
                    ble.send("#WX,天气失败,请检查配置,0,0,0,0,2,")
                    return
                }
                results.append(nil)
            }
        }
        // 兼容旧版：不足 5 项时补 nil，build 里按 nil 处理
        while results.count < 5 { results.append(nil) }
        guard generation == id else { return }
        busy = false
        do { try build(results, place: place) }
        catch {
            info = "天气数据无效"; retryAt = Date().addingTimeInterval(30)
        }
    }

    private func build(_ r: [[String: Any]?], place: String) throws {
        func dict(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }
        func number(_ v: Any?) -> Double? {
            let n = (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "")
            return n?.isFinite == true ? n : nil
        }
        func integer(_ v: Any?, fallback: Int = -1) -> Int {
            guard let n = number(v), abs(n) < 1_000_000 else { return fallback }
            return Int(n.rounded())
        }
        let now = r[0] ?? [:]
        let text = dict(now["condition"])["text"] as? String ?? ""
        guard let temp = number(dict(now["temperature"])["value"]), (-100...70).contains(temp) else {
            throw URLError(.cannotParseResponse)
        }
        let hour = Calendar.current.component(.hour, from: Date())
        let night = hour < 6 || hour >= 19
        let humidity = number(now["humidity"])
        let rh = humidity != nil && (0...1).contains(humidity!) ? Int((humidity! * 100).rounded()) : 0
        let wind = dict(now["wind"])
        let direction = integer(dict(wind["direction"])["degree"])
        let windName = direction >= 0 && direction < 360
            ? ["北", "东北", "东", "东南", "南", "西南", "西", "西北"][((direction + 22) / 45) % 8] + "风" : "风"
        let windText = "\(windName) \(integer(wind["scale"], fallback: 0))级 · 湿度 \(rh)%"
        let hours = QWeatherForecast.parse(r[1], icon: { Self.icon($0, night: $1) })

        let f = DateFormatter(); f.dateFormat = "HH:mm"
        let time = f.string(from: Date())
        // #WX,城市,天气描述,温度,high,low,湿度,图标,时间 —— 高低温用逐小时推算（实况接口无当日高低温）
        let hi = hours.map { $0.temperature }.max() ?? Int(temp.rounded())
        let lo = hours.map { $0.temperature }.min() ?? Int(temp.rounded())
        let cityLine = "\(place) · \(text)"
        ble.send("#WX,\(cityLine),\(windText),\(Int(temp.rounded())),\(hi),\(lo),\(rh),\(Self.icon(text, night: night)),\(time)")
        // #W,图标,温度,时间,H,个数,{时刻,图标,温度,降雨%}...
        var w = "#W,\(Self.icon(text, night: night)),\(Int(temp.rounded())),\(time),H,\(hours.count)"
        for h in hours { w += ",\(h.hour),\(h.icon),\(h.temperature),\(h.probability)" }
        ble.send(w)

        // ===== MotoNav 同款三页扩展数据 =====
        // 分钟级降水（未来 2 小时，每 5 分钟一根，最多 24 根），单位 mm ×100
        let rainSrc = r.count > 2 ? dict(r[2]) : [:]
        let bars = (rainSrc["minutely"] as? [[String: Any]] ?? []).prefix(24).map { item -> Int in
            guard let n = number(item["precip"]), n >= 0 else { return -1 }
            return Int(min(9999, (n * 100).rounded()))
        }
        let rainAvailable = bars.contains { $0 >= 0 }
        // 空气质量 AQI
        let airSrc = r.count > 3 ? dict(r[3]) : [:]
        let indexes = airSrc["indexes"] as? [[String: Any]] ?? []
        let airIdx = indexes.first { $0["code"] as? String == "cn-mee" } ?? indexes.first ?? [:]
        let aqi = integer(airIdx["aqi"])
        // 气象预警（过滤已取消/过期）
        let alertSrc = r.count > 4 ? dict(r[4]) : [:]
        let alerts = (alertSrc["alerts"] as? [[String: Any]] ?? []).filter { a in
            dict(a["messageType"])["code"] as? String != "cancel" &&
            (QWeatherForecast.timestamp(a["expireTime"] as? String ?? "") ?? .distantFuture) > Date()
        }
        func severity(_ a: [String: Any]) -> Int {
            ["minor": 1, "moderate": 2, "severe": 3, "extreme": 4][a["severity"] as? String ?? ""] ?? 1
        }
        let alertLevel = alerts.map { severity($0) }.max() ?? 0
        // #WXR,aqi,预警数,等级,降水柱数,r0,r1,...
        var wr = "#WXR,\(aqi),\(alerts.count),\(alertLevel),\(bars.count)"
        for b in bars { wr += ",\(b)" }
        ble.send(wr)

        // 中文文本走 #WXE,<槽位>,<文字>：固件字库本地渲染
        // 槽位 4=降水摘要，5=预警标题，1..3=预警描述/防御指南
        // 半角逗号/换行会截断固件按逗号分帧，统一替换为全角/空格（与歌词 safeLyric 同理）
        func wxSafe(_ s: String) -> String {
            s.replacingOccurrences(of: ",", with: "，")
             .replacingOccurrences(of: "\n", with: " ")
             .replacingOccurrences(of: "\r", with: " ")
        }
        let rainSummary = rainSrc["summary"] as? String ?? "降水预报暂不可用"
        ble.send("#WXE,4,\(wxSafe(rainSummary))")
        if let top = alerts.max(by: { severity($0) < severity($1) }) {
            let headline = top["headline"] as? String ?? "气象预警"
            ble.send("#WXE,5,\(wxSafe(headline))")
            let detailFields = [top["description"] as? String, top["instruction"] as? String].compactMap { $0 }
            for (i, txt) in detailFields.prefix(3).enumerated() {
                ble.send("#WXE,\(i + 1),\(wxSafe(String(txt.prefix(60))))")
            }
        } else {
            ble.send("#WXE,5,当前位置暂无有效预警")
        }
        // 空气质量中文描述放槽位 0（主天气页底部也复用）
        if let airName = airIdx["category"] as? String { ble.send("#WXE,0,空气质量 \(wxSafe(airName))") }

        _ = rainAvailable
        info = "\(place) \(text) \(Int(temp.rounded()))°；逐小时 \(hours.count)；预警 \(alerts.count)"
        lastAt = Date()
    }

    /// 天气文字 → 图标编号（照抄 MotoNav Weather.icon）
    static func icon(_ text: String, night: Bool) -> Int {
        if text.contains("雷") { return 5 }
        if text.contains("冰雹") || (text.contains("雪") && text.contains("雨")) { return 8 }
        if text.contains("雪") { return 6 }
        if text.contains("暴雨") || text.contains("大雨") { return 4 }
        if text.contains("雨") { return 3 }
        if text.contains("雾") || text.contains("霾") { return 7 }
        if text.contains("沙") || text.contains("尘") { return 9 }
        if text.contains("阴") { return 2 }
        if text.contains("云") { return night ? 11 : 1 }
        if text.contains("晴") { return night ? 10 : 0 }
        return 2
    }
}

/// 和风天气 KEY 设置页（照抄 MotoNav WeatherSettingsView）
struct WeatherKeyView: View {
    @ObservedObject private var wx = QWeather.shared
    @Environment(\.dismiss) private var dismiss
    @State private var host = QWeather.shared.host
    @State private var key = QWeather.shared.key
    @State private var error = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("天气页需要配置 KEY", systemImage: "key.fill")
                            .font(.headline).foregroundColor(.accentColor)
                        Text("圆屏天气页已换成 MotoNav 同款黑色矢量风格，数据来自和风天气（QWeather），需填写 API Host 和 API Key。KEY 只保存在这台手机。")
                            .font(.subheadline).foregroundColor(.secondary)
                    }
                    GroupBox("怎么申请（个人实名认证后有免费额度）") {
                        VStack(alignment: .leading, spacing: 10) {
                            step(1, "打开 developer.qweather.com，注册并实名认证")
                            step(2, "控制台 → 创建项目 → 添加 KEY，开通「天气」服务")
                            step(3, "在创建 KEY 页面会显示 API Host（形如 xxxx.qweatherapi.com）和 API Key，填入下面")
                            step(4, "保存后点「立即刷新天气」，圆屏天气页即可显示")
                        }.padding(.vertical, 4)
                    }
                    GroupBox("API Host 与 Key") {
                        VStack(alignment: .leading, spacing: 10) {
                            TextField("API Host：xxxx.qweatherapi.com", text: $host)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)
                            SecureField("API Key", text: $key)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)
                            Link("打开和风天气控制台", destination: URL(string: "https://console.qweather.com/")!)
                                .font(.subheadline)
                        }
                    }
                    Button {
                        do { try wx.save(host: host, key: key.trimmingCharacters(in: .whitespacesAndNewlines)); error = "" }
                        catch { self.error = error.localizedDescription }
                    } label: {
                        Text("保存天气配置").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                    if !error.isEmpty { Text(error).foregroundColor(.orange).font(.footnote) }
                    Button("立即刷新天气") { wx.request(force: true) }
                    Text(wx.displaySummary).font(.footnote).foregroundColor(.secondary)
                    Text("和风天气数据来源：qweather.com · 预警可能延迟，请以官方最新发布为准。")
                        .font(.footnote).foregroundColor(.secondary)
                }.padding()
            }
            .navigationTitle("天气 KEY")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
    private func step(_ n: Int, _ t: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").font(.caption.bold()).foregroundColor(.white)
                .frame(width: 18, height: 18).background(Circle().fill(Color.accentColor))
            Text(t).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }
}
