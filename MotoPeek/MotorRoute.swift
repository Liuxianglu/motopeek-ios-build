import Foundation
import CoreLocation

// ============================================================================
// 网页摩托车路线：高德 iOS 导航 SDK 没有独立摩托算路接口（官方 MotoNav iOS
// 也是用驾车算路冒充）。真正的摩托路线来自高德网页 getMotorRoutePlan，
// 实测无需登录即可返回。这里只做「抓路线 + 解析成坐标折线 + 转向指令」，
// 导航播放复用现有 MapFeeder / BleLink，不涉及高德 SDK 算路 ID。
// 接口非公开，可能失效；失败时调用方回退到驾车算路。
// ============================================================================

struct MotorPoint {
    let lat: Double
    let lng: Double
    var name = ""
    var id = ""
}

struct MotorStep {
    let instruction: String
    let action: String          // 右转 / 左转 / 向右前方行驶 ...
    let distance: Int           // 本段距离（米）
    let duration: Int           // 本段耗时（秒）
    let end: Int                // 本段末点在 points 里的下标
}

struct MotorRoute: Identifiable {
    let id = UUID()
    let points: [MotorPoint]    // 整条路线坐标（高德 GCJ-02）
    let steps: [MotorStep]
    let distance: Int           // 总米数
    let duration: Int           // 总秒数
    let lights: Int             // 红绿灯数
    let startName: String
    let endName: String
    let start: MotorPoint
    let end: MotorPoint
    var cum: [Double] = []      // 每个点距起点的累计米数

    var totalMeters: Double { cum.last ?? 0 }
    var coords: [CLLocationCoordinate2D] {
        points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng) }
    }

    /// 同 MotoNav 的 RouteShape.at(progress:)：按累计米数在相邻折线点之间线性插值。
    /// 高德摩托网页接口返回的折线点很稀疏（实测中位 41m、平均 54m、最长 383m），
    /// 直接取 points[i] 会让车标隔 2.5 秒（长直线段甚至 7~23 秒）才跳一次，
    /// 而剩余里程/ETA 是按连续的 distance 算的 —— 这就是「数字连续变、只有箭头
    /// 几秒一跳」的根因，手机端与圆屏共用这一个坐标，两端一起跳。
    /// 参考官方实现后，车标每帧（0.4s）沿折线推进约 6.7m，不再有台阶。
    func at(_ metres: Double) -> MotorPoint {
        guard points.count > 1 else { return points.first ?? MotorPoint(lat: 0, lng: 0) }
        let s = min(totalMeters, max(0, metres))
        var lo = 1, hi = points.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if cum[mid] < s { lo = mid + 1 } else { hi = mid } }
        let span = cum[lo] - cum[lo - 1]
        let f = span > 0 ? min(1, max(0, (s - cum[lo - 1]) / span)) : 0
        let a = points[lo - 1], b = points[lo]
        return MotorPoint(lat: a.lat + (b.lat - a.lat) * f,
                          lng: a.lng + (b.lng - a.lng) * f)
    }
}

enum MotorRouteError: LocalizedError {
    case badStatus(String)
    case noRoute
    case badData(String)
    var errorDescription: String? {
        switch self {
        case .badStatus(let s): return s
        case .noRoute: return "高德未返回摩托车路线"
        case .badData(let s): return "摩托路线数据异常：\(s)"
        }
    }
}

enum MotorRoutes {
    private static let ua = "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36"

    /// 抓高德网页摩托路线。start/end 均为 GCJ-02 坐标。
    static func load(start: MotorPoint, end: MotorPoint,
                     vias: [MotorPoint] = []) async throws -> [MotorRoute] {
        var comp = URLComponents(string: "https://amap-pc-ssr.amap.com/ssr/api/getMotorRoutePlan")!
        comp.queryItems = [
            .init(name: "fromX", value: "\(start.lng)"),
            .init(name: "fromY", value: "\(start.lat)"),
            .init(name: "toX", value: "\(end.lng)"),
            .init(name: "toY", value: "\(end.lat)")
        ]
        if !start.id.isEmpty { comp.queryItems?.append(.init(name: "originid", value: start.id)) }
        if !end.id.isEmpty { comp.queryItems?.append(.init(name: "destinationid", value: end.id)) }
        if !vias.isEmpty {
            comp.queryItems?.append(.init(name: "waypoints",
                value: vias.map { "\($0.lng),\($0.lat)" }.joined(separator: ";")))
        }
        var req = URLRequest(url: comp.url!)
        req.timeoutInterval = 20
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.amap.com/", forHTTPHeaderField: "Referer")
        let (bytes, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse {
            if [401, 403].contains(http.statusCode) {
                throw MotorRouteError.badStatus("高德要求登录或验证，请在网页登录后重试")
            }
            guard http.statusCode == 200 else {
                throw MotorRouteError.badStatus("网页算路失败（\(http.statusCode)）")
            }
        }
        guard bytes.count <= 8 * 1024 * 1024 else {
            throw MotorRouteError.badData("数据过大")
        }
        return try parse(bytes, start: start, end: end)
    }

    static func parse(_ bytes: Data, start: MotorPoint, end: MotorPoint) throws -> [MotorRoute] {
        guard let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              int(json["code"]) == 1,
              let paths = json["data"] as? [[String: Any]], !paths.isEmpty else {
            throw MotorRouteError.noRoute
        }
        return try paths.map { path in
            guard let rawSteps = path["steps"] as? [[String: Any]], !rawSteps.isEmpty else {
                throw MotorRouteError.badData("路线缺少分段")
            }
            var points: [MotorPoint] = []
            var steps: [MotorStep] = []
            for s in rawSteps {
                guard let poly = s["polyline"] as? String, !poly.isEmpty else {
                    throw MotorRouteError.badData("路线缺少坐标")
                }
                let startIdx = max(0, points.count - 1)
                for pair in poly.split(separator: ";") {
                    let xy = pair.split(separator: ",")
                    guard xy.count == 2, let lng = Double(xy[0]), let lat = Double(xy[1]),
                          lat.isFinite, lng.isFinite, abs(lat) <= 90, abs(lng) <= 180 else { continue }
                    if let last = points.last, abs(last.lat - lat) < 1e-7, abs(last.lng - lng) < 1e-7 { continue }
                    guard points.count < 150000 else { break }
                    points.append(MotorPoint(lat: lat, lng: lng))
                }
                let navi = s["navi"] as? [String: Any]
                steps.append(MotorStep(
                    instruction: s["instruction"] as? String ?? "",
                    action: navi?["action"] as? String ?? "",
                    distance: int(s["step_distance"]),
                    duration: int((s["cost"] as? [String: Any])?["duration"]),
                    end: max(0, points.count - 1)))
                _ = startIdx
            }
            guard points.count >= 2 else { throw MotorRouteError.badData("路线坐标不足") }
            var cum = [Double](repeating: 0, count: points.count)
            for i in 1..<points.count {
                cum[i] = cum[i - 1] + Self.distM(points[i - 1], points[i])
            }
            let cost = path["cost"] as? [String: Any]
            return MotorRoute(
                points: points, steps: steps,
                distance: int(path["distance"]),
                duration: int(cost?["duration"]),
                lights: int(cost?["traffic_lights"]),
                startName: start.name, endName: end.name,
                start: start, end: end, cum: cum)
        }
    }

    private static func int(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) ?? 0 }
        return 0
    }

    static func distM(_ a: MotorPoint, _ b: MotorPoint) -> Double {
        let la = (a.lat + b.lat) / 2 * .pi / 180
        let dx = (b.lng - a.lng) * 111320 * cos(la)
        let dy = (b.lat - a.lat) * 110574
        return hypot(dx, dy)
    }
}
