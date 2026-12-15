import Foundation
import MapKit
import CoreLocation

struct SearchHit: Identifiable {
    let id = UUID()
    let name: String
    let address: String
    let item: MKMapItem
}

/// 一条备选路线方案（搜索后供用户选择）
struct RouteOption: Identifiable {
    let id = UUID()
    let route: MKRoute
    var title: String { "方案 \(index)" }
    var minutes: Int { Int(route.expectedTravelTime / 60) }
    var distanceText: String {
        route.distance < 1000 ? "\(Int(route.distance)) 米" : String(format: "%.1f 公里", route.distance / 1000)
    }
    let index: Int
}

/// 目的地搜索 + 路线规划（摩托车模式：地面道路优先、避开高速提示）。
/// 算好的路线会自动下发到圆屏：#NV 转向信息 + #RT 折线轨迹 + #SP 车速。
final class RoutePlanner: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = RoutePlanner()

    @Published var query = ""
    @Published var hits: [SearchHit] = []
    @Published var status = "输入目的地开始搜索"
    @Published var steps: [String] = []
    @Published var motorcycle = true
    @Published var amapKey = ""          // 可选：填高德 Key 后走高德路径规划
    @Published var waypoints: [SearchHit] = []   // 途经点（最多三个）
    @Published var recent: [String] = []         // 最近去过（本地保存）
    @Published var cruising = false

    // 路线方案选择 + 模拟导航
    @Published var routeOptions: [RouteOption] = []
    @Published var selectedRouteIndex = 0
    @Published var simSpeed = 60                 // 模拟导航速度档位 km/h
    @Published var simulating = false
    @Published var destinationName = ""
    private var simTimer: Timer?
    private var simProgress: Double = 0          // 0~1 沿路线进度
    private var simCoords: [CLLocationCoordinate2D] = []

    private let ble = BleLink.shared
    private let loc = CLLocationManager()
    private var here: CLLocation?
    private var running: MKLocalSearch?
    private var lastDestination: SearchHit?

    // 实时导航：完整路线（经纬度）+ 规划信息，GPS 更新时投影成车头朝上坐标
    private var routeCoords: [CLLocationCoordinate2D] = []
    private var routeTotal: CLLocationDistance = 0
    private var navRoad = ""
    private var navEta = ""
    private var navTurn = 0
    private var lastProjectAt: Date = Date()
    private var lastSentPoints = ""     // 去重：坐标没明显变化就不重复下发

    func addWaypoint(_ h: SearchHit) {
        guard waypoints.count < 3 else { status = "途经点最多三个"; return }
        waypoints.append(h)
        status = "已添加 \(waypoints.count) 个途经点"
    }
    func clearWaypoints() { waypoints.removeAll() }

    func remember(_ name: String) {
        var r = recent.filter { $0 != name }
        r.insert(name, at: 0)
        recent = Array(r.prefix(8))
        UserDefaults.standard.set(recent, forKey: "motopeek.recent")
    }

    /// 巡航模式：不设目的地，圆屏只显示地图与道路提醒（here 驱动车速）
    func startCruise() {
        cruising = true
        status = "巡航中：查看地图与道路提醒"
        ble.send("#NV,巡航,沿当前道路行驶,0,,0")
    }
    func stopCruise() { cruising = false; end() }

    override init() {
        super.init()
        recent = UserDefaults.standard.stringArray(forKey: "motopeek.recent") ?? []
        loc.delegate = self
        loc.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        loc.requestWhenInUseAuthorization()
        loc.startUpdatingLocation()
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations ls: [CLLocation]) {
        guard let c = ls.last else { return }
        here = c
        let kmh = max(0, Int((c.speed < 0 ? 0 : c.speed) * 3.6))
        ble.send("#SP,\(kmh)")
        // 有规划路线时，实时投影前方路线到圆屏（车头朝上、车固定）
        if !routeCoords.isEmpty {
            projectRouteToScreen(c)
        }
    }

    /// 把 GPS 朝向与前方路线实时换算成圆屏坐标（车固定在 233,300，车头朝上）。
    /// 圆屏 #RT 收的是绝对坐标点，第 0 点即车位置；这样车标固定、地图路线绕车旋转/移动。
    private func projectRouteToScreen(_ loc: CLLocation) {
        let now = Date()
        guard now.timeIntervalSince(lastProjectAt) >= 0.4 else { return }  // 最多 2.5fps，省电省 BLE
        lastProjectAt = now
        let course = loc.course >= 0 ? loc.course : 0     // 真北顺时针角度
        let car = loc.coordinate

        // 找到车上/off-route 最近的一段，收集车之后沿路 10 个采样点
        var pts: [CLLocationCoordinate2D] = [car]
        if routeCoords.count >= 2 {
            // 找最近点索引
            var best = 0; var bestD = CLLocationDistanceMax
            for i in routeCoords.indices {
                let d = distance(car, routeCoords[i])
                if d < bestD { bestD = d; best = i }
            }
            // 从最近点往前取样（含车当前位置到最近点的连线）
            let remaining = max(0, routeTotal - bestD)
            let step = max(1, (routeCoords.count - 1 - best) / 9)
            var i = best
            while i < routeCoords.count && pts.count < 11 {
                pts.append(routeCoords[i]); i += step
            }
            // 剩余距离实时刷新（车保持朝上，距离递减）：#NV,road,instruction,dist,eta,turn
            let distText = remaining < 1000 ? "\(Int(remaining))m" : String(format: "%.1fkm", remaining / 1000)
            ble.send("#NV,\(navRoad),,\(distText),\(navEta),\(navTurn)")
        }
        // 经纬度 → 车头朝上局部坐标：世界(east,north)转到车体(forward,right)，前方映射到屏幕上方
        let a = course * .pi / 180
        let sa = sin(a), ca = cos(a)
        var out: [String] = ["#RT"]
        for p in pts {
            let (ex, ny) = localOffset(from: car, to: p)   // 东/北方向米
            // 前方 = 沿车头朝向的距离；右方 = 垂直于车头的横向距离
            let forward = ex * sa + ny * ca
            let right = ex * ca - ny * sa
            // 车固定在(233,300)，前方为屏幕上方 y 减小；比例 1 米≈1.1px，限幅
            let sx = max(20, min(446, 233 + Int(right * 1.1)))
            let sy = max(20, min(446, 300 - Int(forward * 1.1)))
            out.append("\(sx),\(sy)")
        }
        let joined = out.joined(separator: ",")
        if joined != lastSentPoints {
            lastSentPoints = joined
            ble.send(joined)
        }
    }

    private func localOffset(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> (Double, Double) {
        let lat0 = a.latitude * .pi / 180
        let dLat = b.latitude - a.latitude
        let dLon = b.longitude - a.longitude
        let north = dLat * 111320.0
        let east = dLon * 111320.0 * cos(lat0)
        return (east, north)
    }
    private func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    func search(_ text: String) {
        guard !text.isEmpty else { return }
        running?.cancel()
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = text
        if let c = here?.coordinate {
            req.region = MKCoordinateRegion(center: c, latitudinalMeters: 60000, longitudinalMeters: 60000)
        }
        let s = MKLocalSearch(request: req)
        running = s
        status = "搜索中…"
        s.start { [weak self] resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.hits = (resp?.mapItems ?? []).map {
                    SearchHit(name: $0.name ?? "未命名", address: $0.placemark.title ?? "", item: $0)
                }
                self.status = self.hits.isEmpty ? "没有结果：\(err?.localizedDescription ?? "")" : "选择目的地开始规划"
            }
        }
    }

    func plan(_ hit: SearchHit) {
        let req = MKDirections.Request()
        req.source = here.map { MKMapItem(placemark: MKPlacemark(coordinate: $0.coordinate)) } ?? MKMapItem.forCurrentLocation()
        req.destination = hit.item
        // 途经点：MapKit 没有公开的 via 属性，用 KVC 尽力设置；失败则退化为只提示
        if !waypoints.isEmpty {
            let vias = waypoints.map { MKMapItem(placemark: MKPlacemark(coordinate: $0.item.placemark.coordinate)) }
            try? req.setValue(vias, forKey: "MKDirectionsRequestViaLocationsKey")
        }
        req.transportType = .automobile      // MapKit 无摩托车类型；摩托车模式在下方做高速规避与提示
        req.requestsAlternateRoutes = true   // 请求多条备选方案
        status = motorcycle ? "规划摩托车路线…" : "规划驾车路线…"
        MKDirections(request: req).calculate { [weak self] resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                let routes = resp?.routes ?? []
                guard !routes.isEmpty else {
                    self.status = self.waypoints.isEmpty ? "规划失败：\(err?.localizedDescription ?? "")" : "带途经点规划失败，尝试不带途经点\n\(err?.localizedDescription ?? "")"
                    return
                }
                self.lastDestination = hit
                self.destinationName = hit.name
                self.remember(hit.name)
                self.cruising = false
                // 按预计用时排序，最多 3 条方案
                let sorted = routes.sorted { $0.expectedTravelTime < $1.expectedTravelTime }.prefix(3)
                self.routeOptions = sorted.enumerated().map {
                    RouteOption(route: $0.element, index: $0.offset + 1)
                }
                self.selectedRouteIndex = 0
                self.status = "已找到 \(self.routeOptions.count) 条路线，请选择方案"
            }
        }
    }

    /// 选中某条方案后，真正把路线下发圆屏（模拟导航与开始导航共用）
    func commitSelectedRoute() {
        guard routeOptions.indices.contains(selectedRouteIndex) else { return }
        let opt = routeOptions[selectedRouteIndex]
        push(route: opt.route, name: destinationName)
    }

    /// 粘贴高德分享的路线链接/文本，提取目的地后规划
    func pasteAmapRoute(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { status = "请先复制高德路线分享文本"; return }
        // 高德分享链接里常含目标名称；优先当关键词搜索
        status = "解析高德分享：\(String(trimmed.prefix(20)))…"
        search(trimmed)
    }

    private func push(route: MKRoute, name: String) {
        let useful = route.steps.filter { $0.distance > 15 }
        steps = useful.prefix(6).map { "\($0.instructions) · \(fmt($0.distance))" }
        status = "\(motorcycle ? "摩托车" : "驾车")路线：\(fmt(route.distance)) / \(Int(route.expectedTravelTime / 60)) 分钟 → 已下发圆屏"

        let first = useful.first
        let instruction = first?.instructions ?? "沿当前道路行驶"
        let road = name
        let dist = fmt(first?.distance ?? route.distance)
        let eta: String = {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            return f.string(from: Date().addingTimeInterval(route.expectedTravelTime))
        }()
        let turn = turnCode(instruction)
        navRoad = road; navEta = eta; navTurn = turn; routeTotal = route.distance

        // 保存完整路线经纬度：GPS 更新时实时投影成车头朝上坐标（视频同款动态导航）
        let n = route.polyline.pointCount
        if n >= 2 {
            let raw = route.polyline.points()
            routeCoords = (0..<n).map { CLLocationCoordinate2D(latitude: raw[$0].y, longitude: raw[$0].x) }
            lastSentPoints = ""
            if let c = here { projectRouteToScreen(c) }   // 立即发第一帧
        } else {
            routeCoords = []
            let pts = polylinePoints(route.polyline, count: 10)
            if !pts.isEmpty { ble.send("#RT," + pts.map { "\($0.0),\($0.1)" }.joined(separator: ",")) }
        }
        ble.send("#NV,\(road),\(clean(instruction)),\(dist),\(eta),\(turn)")
        if motorcycle {
            let highway = useful.filter { $0.instructions.contains("高速") || $0.instructions.contains("快速路") }
            if !highway.isEmpty { ble.send("#WXE,0,摩托车模式：\(highway.count) 段高速/快速路，请留意限行") }
        }
    }

    private func fmt(_ m: CLLocationDistance) -> String {
        m < 1000 ? "\(Int(m))m" : String(format: "%.1fkm", m / 1000)
    }
    private func clean(_ s: String) -> String {
        s.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "\n", with: " ")
    }
    private func turnCode(_ s: String) -> Int {
        if s.contains("掉头") || s.lowercased().contains("u-turn") { return 3 }
        if s.contains("左") || s.lowercased().contains("left") { return 1 }
        if s.contains("右") || s.lowercased().contains("right") { return 2 }
        if s.contains("到达") || s.contains("目的地") { return 4 }
        return 0
    }

    private func polylinePoints(_ pl: MKPolyline, count: Int) -> [(Int, Int)] {
        let n = pl.pointCount
        guard n >= 2 else { return [] }
        let pts = pl.points()
        var xs = [Double](), ys = [Double]()
        for i in 0..<n {
            xs.append(pts[i].x); ys.append(pts[i].y)
        }
        let minX = xs.min() ?? 0, maxX = xs.max() ?? 1
        let minY = ys.min() ?? 0, maxY = ys.max() ?? 1
        let sx = max(maxX - minX, 1), sy = max(maxY - minY, 1)
        var out: [(Int, Int)] = []
        for k in 0..<count {
            let i = min(n - 1, k * (n - 1) / (count - 1))
            let x = 60 + Int((xs[i] - minX) / sx * 346)
            let y = 60 + Int((ys[i] - minY) / sy * 346)
            out.append((x, y))
        }
        return out
    }

    // MARK: - 模拟导航：沿路线按速度档位推进虚拟位置，驱动圆屏动态导航
    func startSimulation() {
        guard routeOptions.indices.contains(selectedRouteIndex) else { return }
        let opt = routeOptions[selectedRouteIndex]
        let n = opt.route.polyline.pointCount
        guard n >= 2 else { status = "该路线无法模拟（点数不足）"; return }
        let raw = opt.route.polyline.points()
        simCoords = (0..<n).map { CLLocationCoordinate2D(latitude: raw[$0].y, longitude: raw[$0].x) }
        // 先真正下发这条路线
        push(route: opt.route, name: destinationName)
        simProgress = 0
        simulating = true
        status = "模拟导航中 · \(simSpeed) km/h"
        simTimer?.invalidate()
        // 每 0.4 秒推进一帧（与真机投影帧率一致）
        simTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.simTick() }
        }
    }

    private func simTick() {
        guard simulating, !simCoords.isEmpty else { return }
        // 每帧按速度推进：速度(km/h)*时间(h)=米；换算成总路程的进度增量
        let metersPerFrame = Double(simSpeed) * 1000 / 3600 * 0.4
        simProgress = min(1, simProgress + metersPerFrame / max(routeTotal, 1))
        // 沿路线找到进度对应的坐标与朝向
        var traveled = simProgress * routeTotal
        var idx = 0
        while idx < simCoords.count - 1 {
            let seg = distance(simCoords[idx], simCoords[idx + 1])
            if traveled <= seg { break }
            traveled -= seg
            idx += 1
        }
        if idx >= simCoords.count - 1 {
            stopSimulation()
            status = "模拟导航到达目的地"
            ble.send("#NV,\(destinationName),,0m,,4")
            return
        }
        let from = simCoords[idx], to = simCoords[idx + 1]
        let segLen = max(distance(from, to), 0.01)
        let f = min(1, traveled / segLen)
        let lat = from.latitude + (to.latitude - from.latitude) * f
        let lon = from.longitude + (to.longitude - from.longitude) * f
        // 朝向：由当前段方向算出真北顺时针角
        let (ex, ny) = localOffset(from: from, to: to)
        var course = atan2(ex, ny) * 180 / .pi
        if course < 0 { course += 360 }
        let car = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        let virtual = CLLocation(coordinate: car, altitude: 0, horizontalAccuracy: 5,
                                 verticalAccuracy: 5, course: course, speed: Double(simSpeed) / 3.6,
                                 timestamp: Date())
        // 直接复用真机投影：车头朝上、车固定、路线流动、距离递减
        lastProjectAt = Date(timeIntervalSince1970: 0)  // 强制投影不被节流
        projectRouteToScreen(virtual)
        ble.send("#SP,\(simSpeed)")
        // 更新进度（用累计到当前段的距离 / 总长）
        var accum = 0.0
        for i in 0..<idx { accum += distance(simCoords[i], simCoords[i + 1]) }
        simProgress = min(1, (accum + traveled) / max(routeTotal, 1))
    }

    func stopSimulation() {
        simulating = false
        simTimer?.invalidate()
        simTimer = nil
    }

    /// 开始真实导航：下发选中方案，停止模拟
    func startRealNavigation() {
        stopSimulation()
        commitSelectedRoute()
        status = "开始导航：\(destinationName)（\(routeOptions.indices.contains(selectedRouteIndex) ? routeOptions[selectedRouteIndex].distanceText : "")）"
    }

    /// 高德 Web 路径规划（可选，用户填 Key 生效）；返回 polyline 字符串供后续扩展
    func planWithAmap(_ hit: SearchHit) {
        guard !amapKey.isEmpty, let o = here?.coordinate else { plan(hit); return }
        let d = hit.item.placemark.coordinate
        let u = "https://restapi.amap.com/v3/direction/driving?key=\(amapKey)"
            + "&origin=\(o.longitude),\(o.latitude)&destination=\(d.longitude),\(d.latitude)&extensions=all&strategy=0"
        guard let url = URL(string: u) else { plan(hit); return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self,
                      let data,
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let route = (j["route"] as? [String: Any]),
                      let paths = route["paths"] as? [[String: Any]],
                      let p = paths.first else { self?.plan(hit); return }
                let distance = Double(p["distance"] as? String ?? "0") ?? 0
                let duration = Double(p["duration"] as? String ?? "0") ?? 0
                let steps = p["steps"] as? [[String: Any]] ?? []
                let ins = steps.first?["instruction"] as? String ?? "沿当前道路行驶"
                let f = DateFormatter(); f.dateFormat = "HH:mm"
                self.status = "高德路线：\(self.fmt(distance)) / \(Int(duration / 60)) 分钟 → 已下发圆屏"
                self.ble.send("#NV,\(hit.name),\(self.clean(ins)),\(self.fmt(distance)),\(f.string(from: Date().addingTimeInterval(duration))),\(self.turnCode(ins))")
                // 高德 steps 的 polyline 抽稀成 8 点
                var coords: [(Double, Double)] = []
                for s in steps {
                    for seg in (s["polyline"] as? String ?? "").split(separator: ";") {
                        let c = seg.split(separator: ",")
                        if c.count == 2, let a = Double(c[0]), let b = Double(c[1]) { coords.append((a, b)) }
                    }
                }
                if coords.count >= 2 {
                    let xs = coords.map { $0.0 }, ys = coords.map { $0.1 }
                    let mnx = xs.min() ?? 0, mxx = xs.max() ?? 1, mny = ys.min() ?? 0, mxy = ys.max() ?? 1
                    var parts: [String] = ["#RT"]
                    for k in 0..<8 {
                        let c = coords[min(coords.count - 1, k * (coords.count - 1) / 7)]
                        let x = 60 + Int((c.0 - mnx) / max(mxx - mnx, 0.0001) * 346)
                        let y = 60 + Int((c.1 - mny) / max(mxy - mny, 0.0001) * 346)
                        parts.append("\(x),\(y)")
                    }
                    self.ble.send(parts.joined(separator: ","))
                }
            }
        }.resume()
    }

    func end() {
        stopSimulation()
        ble.send("C")
        ble.send("#RT,")
        routeCoords = []
        routeTotal = 0
        lastSentPoints = ""
        cruising = false
        routeOptions = []
        status = "导航已结束"
    }
}
