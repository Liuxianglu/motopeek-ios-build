import Foundation
import CoreLocation
import SwiftUI
import UIKit
import MapKit
import ObjectiveC
import AVFoundation
import AMapFoundationKit
import AMapNaviKit
import AMapSearchKit
// 地图符号(MAMapView 等)由 Objective-C 桥接头暴露，不 import MAMapKit module。

// MotoPeek 导航（高德 SDK 版）
// 参考老版 New-MotoNav 的成熟实现，替换为高德 iOS SDK：
//  - 高德「输入提示」搜索地点，驾车算路（躲避拥堵 + 实时路况 + 不走高速，贴近摩托）
//  - 一次规划最多 3 条方案供选择；模拟导航用 SDK startEmulatorNavi 跑完整路线（60/100/120 km/h）
//  - SDK 导航回调翻译成 NavBase 圆屏协议：方向串 "L,120"（橙环）、#e（剩余/ETA）、#v（车速）、
//    C（清屏）、A,0（到达）、#z,1（巡航）；光栅底图/真实路线由 MapFeeder 走 'M' bulk 下发。

struct SearchHit: Identifiable {
    let id = UUID()
    let name: String
    let address: String
    let lat: Double
    let lng: Double
    var item: MKMapItem {
        MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lng)))
    }
}

struct RouteOption: Identifiable {
    let id: Int                 // 高德路线编号；摩托路线用数组下标 (1000+i) 区分
    let index: Int
    let label: String
    let seconds: Int
    let meters: Int
    let lights: Int             // 红绿灯数（官方方案卡片同款字段）
    let toll: Int               // 收费（分）
    var isMotor: Bool { id >= 1000 }   // 网页摩托路线（走轨迹播放，非 SDK 算路）
    var minutes: Int { max(1, (seconds + 30) / 60) }
    var distanceText: String { meters < 1000 ? "\(meters) 米" : String(format: "%.1f 公里", Double(meters) / 1000) }
    var detailText: String {
        var parts = ["约 \(minutes) 分钟", distanceText]
        if lights > 0 { parts.append("\(lights) 个红绿灯") }
        if toll > 0 { parts.append("收费 ¥\(toll / 100)") }
        return parts.joined(separator: " · ")
    }
}

final class RoutePlanner: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = RoutePlanner()
    /// 复用的 ETA 格式化器：模拟导航每帧都要算到达时间，避免反复 new DateFormatter。
    private static let hhmmFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()
    private let ble = BleLink.shared
    private let loc = CLLocationManager()
    private var here: CLLocation?
    private var hereGCJ: (lat: Double, lng: Double)?

    // MARK: - 高德 Key（必填门禁）
    @Published var amapKey: String {
        didSet { UserDefaults.standard.set(amapKey, forKey: "motopeek.amapkey") }
    }
    var keyReady: Bool { !amapKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// 填了 / 换了 Key 后立即生效，不用重启 App
    func applyKey() {
        let k = amapKey.trimmingCharacters(in: .whitespacesAndNewlines)
        AMapServices.shared().apiKey = k
        rebuildSearchAPI()
    }

    /// 高德搜索 API 必须在 Key 写进 AMapServices **之后** 才能创建。
    /// 老逻辑在 init 里先建 API 后写 Key，导致首次安装（还没填 Key）时创建了一个哑实例；
    /// 用户随后填了 Key，API 却还是那个哑的，点搜索静默失败，重启 App 才恢复 —— 正是"重启一下又有"。
    /// 这里统一保证：Key 已写、且创建时用的 Key == 当前 Key，否则重建。
    private func ensureSearchAPI() {
        let k = amapKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if AMapServices.shared().apiKey != k { AMapServices.shared().apiKey = k }
        if searchAPI == nil || searchAPIBuiltWithKey != k { rebuildSearchAPI() }
    }

    // MARK: - 界面状态
    @Published var query = ""
    @Published var hits: [SearchHit] = []
    @Published var status = "输入目的地开始搜索（需先设置高德 Key）"
    /// 分享路线导入结果：显式弹窗反馈，避免用户点了导入却"没反应"
    @Published var shareNotice = ""
    @Published var showShareNotice = false
    @Published var steps: [String] = []
    @Published var cruising = false
    /// 摩托网页路线用自绘地图播放轨迹（高德 iOS SDK 没有摩托导航视图）
    @Published var motorNavigating = false
    @Published var waypoints: [SearchHit] = []
    @Published var recent: [String] = []
    @Published var motorcycle = true          // 路线车型：true=摩托，false=自行车/驾车
    @Published var avoidHighway = true        // 不走高速（独立于车型，摩托默认也走不了高速）
    @Published var routeOptions: [RouteOption] = []
    @Published var selectedRouteIndex = 0
    @Published var simSpeed: Int = 60 {
        didSet { if simulating { AMapNaviDriveManager.sharedInstance().setEmulatorNaviSpeed(Int32(simSpeed)) } }
    }
    @Published var simulating = false
    @Published var navigating = false
    @Published var destinationName = ""

    // 给 App 内嵌地图用的数据
    @Published var mapCoords: [CLLocationCoordinate2D] = []
    @Published var destCoord: CLLocationCoordinate2D?
    @Published var myCoord: CLLocationCoordinate2D?
    /// 摩托轨迹播放时的车头朝向（手机自绘地图用）
    @Published var myHeading = 0.0
    @Published var remainText = ""
    // 导航页 HUD（照 MotoNav 导航界面布局，数据来自 AMapNaviInfo / AMapNaviLocation）
    @Published var showNaviScreen = false
    @Published var naviTurnDir = "S"
    @Published var naviTurnMeters = -1
    @Published var naviInstruction = ""
    @Published var naviRemainMeters = -1
    @Published var naviRemainSeconds = -1
    /// 剩余路程红绿灯个数（高德 routeRemainTrafficLightCount）→ 圆屏底部行程条 🚦N
    @Published var naviRemainLights = 0
    @Published var naviETA = "--:--"
    @Published var naviSpeedKmh = 0
    /// SDK 首帧 updateNaviInfo 是否已到（用于区分「定位没数据」与「回调链路故障」）
    @Published var naviInfoReceived = false
    @Published var naviLaneImage: UIImage?
    @Published var naviCrossImage: UIImage?
    @Published var showArrived = false
    @Published var simulationPaused = false
    @Published var voiceMuted = false
    /// 高德导航语音播报（AVSpeechSynthesizer；MotoNav 的 Speech 同类机制）
    private let speech = AVSpeechSynthesizer()
    var speechSpeaking: Bool { speech.isSpeaking }
    /// 真实地图底图中心（给 MapFeeder 用）
    @Published var mapCenter: CLLocationCoordinate2D?

    private var searchAPI: AMapSearchAPI?
    /// 高德搜索实例是按创建时的 Key 初始化的：首次没填 Key 时创建的实例是"哑"的，
    /// 后来填了 Key 也不会自己恢复（重启 App 才重建）。记录创建时的 Key，Key 变了就重建。
    private var searchAPIBuiltWithKey = ""
    /// 当前在飞的输入提示请求 + 超时兜底，避免"点了没反应"时界面永远停在「搜索中…」
    private var currentSearchReq: AMapInputTipsSearchRequest?
    private var searchTimeout: Timer?
    private let searchCb = SearchCallbacks()
    private let naviCb = NaviCallbacks()
    private var routeCoords: [CLLocationCoordinate2D] = []
    private var tick: Timer?
    private var baseDist = 0
    private var baseAt = Date()
    private var speedMps = 0.0
    /// 位姿推算锚点：高德 onNaviLocation 约每 3 秒才来一次（截图抢占所致），
    /// 两次回调之间由 tickFn 按速度/航向线性外推，圆屏 #p 每 0.4 秒平滑推进；
    /// 新回调到来即重置锚点，避免长弯道累积漂移。
    private var poseAnchor: CLLocationCoordinate2D?
    private var poseAnchorAt = Date.distantPast
    private var poseAnchorHeading = 0.0
    private var poseAnchorKmh = 0
    private var finishing = false
    /// 每次 startNavi 递增，用于丢弃上一程迟到的结束回调（stopNavi 可能异步触发）
    private var naviGeneration = 0
    /// 每次 plan() 递增：算路回调只认当前代次（同 MotoNav ArrivalPolicy 的会话隔离）
    private(set) var planGeneration = 0
    /// dataRepresentative 是否已注册，避免每次 plan/start 重复 add
    private var callbacksAttached = false
    /// 任一导航数据流（naviInfo 或 naviLocation）到过即置位，避免只有 location 时被看门狗误杀
    private var naviDataReceived = false
    /// 本程启动时刻：SDK 接受启动但首帧导航数据一直不来时的看门狗基准
    private var naviStartAt = Date()
    /// 本程路线去重 key：startNavi 首次发与 onNaviLocation 兜底补发共用，避免重复打大包
    private var activeRouteKey = ""
    private var lastDir = "S"
    private var lastInstruction = ""
    private var remainSeconds = 0
    /// NavBase 圆屏命令去重
    private var lastGuidance = ""
    private var lastTrip = ""
    private var lastRoadText = ""
    private var lastBottomText = ""
    private var lastRouteKey = ""
    private var lastGpsWeak = false
    private var lastCamMsg = ""
    private var lastSpeedCamMsg = ""
    private var lastLaneMsg = ""
    /// 新旧两种「算路成功」回调可能各来一次，0.5 秒内只处理第一次（同 MotoNav）
    private var lastRouteDoneAt = Date.distantPast

    // MARK: - 网页摩托路线（真·摩托方案，走坐标轨迹播放，绕开 SDK 驾车算路）
    private var motorRoutes: [MotorRoute] = []     // 网页抓到的摩托方案，与 routeOptions 一一对应
    private var motorTimer: Timer?                 // 轨迹播放定时器
    // v1.0.35：手机车标 0.06s 高频插值，BLE #p 仍 0.35s 一次（圆屏固件自己连续推算）。
    private var lastMotorBleAt = Date.distantPast
    private var motorProgress = 0.0                // 已走米数
    private var motorStepIndex = 0                 // 当前所在分段
    private var motorCum: [Double] = []
    private var motorRoute: MotorRoute?
    private var motorGeneration = 0                // 代次：停止后迟到的 tick 全部作废
    private var motorLastTick = Date()
    private var motorLastDir = ""
    private var motorSpokenStep = -1          // v1.0.36 摩托导航转向语音播报去重
    private var motorRoadSent = ""
    private var motorFooterSent = ""
    private var motorArrived = false
    private var motorUseGPS = false                    // 真·摩托导航：用系统定位推进，不按模拟速度跑
    private var motorGpsKmh = 0
    private var motorGpsHeading = 0.0
    /// SDK 导航必须等 PeekDriveViewRep 注册 data representative 后再 start，
    /// 否则手机导航视图拿不到路线/车标（只剩底图 + HUD）。
    private var pendingNaviStart: (emulate: Bool, option: RouteOption)?

    override init() {
        amapKey = UserDefaults.standard.string(forKey: "motopeek.amapkey") ?? ""
        super.init()
        recent = UserDefaults.standard.stringArray(forKey: "motopeek.recent") ?? []
        loc.delegate = self
        loc.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        loc.requestWhenInUseAuthorization()
        loc.startUpdatingLocation()
        searchCb.owner = self
        naviCb.owner = self
        // 顺序关键：先把 Key 写进 SDK，再创建依赖它的搜索实例（见 ensureSearchAPI 注释）。
        if keyReady { AMapServices.shared().apiKey = amapKey.trimmingCharacters(in: .whitespacesAndNewlines) }
        rebuildSearchAPI()
        attachNavi()
    }

    private func rebuildSearchAPI() {
        searchTimeout?.invalidate(); searchTimeout = nil
        currentSearchReq = nil
        searchAPI?.delegate = nil
        let k = amapKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { searchAPI = nil; searchAPIBuiltWithKey = ""; return }
        guard let api = AMapSearchAPI() else {
            status = "搜索服务创建失败：请检查网络后重启 App"
            searchAPI = nil; searchAPIBuiltWithKey = ""
            return
        }
        if let d = (searchCb as AnyObject) as? AMapSearchDelegate { api.delegate = d }
        searchAPI = api
        searchAPIBuiltWithKey = k
    }

    private func attachNavi() {
        let m = AMapNaviDriveManager.sharedInstance()
        m.delegate = nil
        // 同 MotoNav installCallbacks：先解绑旧的数据代表，再装当前会话的回调，
        // 否则 plan()/startNavi() 多次 add 会让 updateNaviInfo/Location 被重复处理。
        if callbacksAttached, let rep = naviCb.asDataRepresentative {
            m.removeDataRepresentative(rep)
        }
        callbacksAttached = false
        if let d = (naviCb as AnyObject) as? AMapNaviDriveManagerDelegate { m.delegate = d }
        // 导航过程数据（诱导/位姿/路况/电子眼/车道/路口图）走 DataRepresentable，
        // 必须单独注册，否则这些回调一个都不会到 —— 手机 HUD 不更新、圆屏车标不动。
        if let rep = naviCb.asDataRepresentative {
            m.addDataRepresentative(rep)
            callbacksAttached = true
        }
    }

    /// 会话代次门禁：导航回调只接受当前这一程；算路回调只接受当前这一次规划。
    /// 上一程 stopNavi 的迟到回调、换目的地后的旧算路结果全部在这里被丢弃。
    func accepts(_ gen: Int, plan: Int, guidance: Bool) -> Bool {
        if gen == naviGeneration, navigating, !finishing { return true }
        if !guidance, plan == planGeneration, !navigating { return true }
        return false
    }

    // MARK: - 定位
    func locationManager(_ m: CLLocationManager, didUpdateLocations ls: [CLLocation]) {
        guard let c = ls.last else { return }
        here = c
        hereGCJ = RoutePlanner.wgsToGcj(c.coordinate.latitude, c.coordinate.longitude)
        // v1.0.32：摩托导航中，手机箭头车标只读 motorRender 的路线插值点。
        // 之前这里无条件用系统 GPS 覆盖 myCoord（真机物理位置），0.4s 后
        // 又被 motorRender 拉回路线 —— 手机箭头「不定时偏移一下又回来」。
        // 摩托位姿统一由 motorRender/myCoord 单一出口负责，系统定位不再插手。
        if !motorNavigating { myCoord = c.coordinate }
        // 摩托真导航：高德 SDK 没有摩托算路，轨迹播放改由系统 GPS 推进。
        // 模拟导航仍由 motorTimer 按 simSpeed 跑，不进这里。
        if motorUseGPS, motorRoute != nil, navigating, !simulationPaused {
            motorOnRealLocation(c)
            return
        }
        let kmh = max(0, Int((c.speed < 0 ? 0 : c.speed) * 3.6))
        let bearing = c.course < 0 ? 0 : c.course
        // NavBase 位姿：#p,frameId,x分米,y分米,hdg,kmh。frameId 必须与光栅/路线包头一致，
        // 所以由 MapFeeder（持有 MapGeo.Frame）统一发，绝不在这里另拼一套经纬度协议。
        // 关键：#p 会让固件把主页切成导航地图。待机（没点导航/巡航）时绝不发 #p，
        // 否则系统定位一更新，小圆屏就从马里奥主页自动跳到导航页。仅在导航/巡航中上报位姿。
        // 导航中位姿只认高德 SDK 的 updateNaviLocation（吸附到路线、GCJ-02）。
        // 同 MotoNav：手机系统定位只在巡航时用；两套坐标同时发 #p 会让圆屏车标抖动/偏移。
        if cruising, let g = hereGCJ {
            MapFeeder.shared.onLocation(lat: g.lat, lng: g.lng, bearing: bearing, kmh: kmh)
        }
        // 巡航（无 SDK 导航数据流）时车速由系统定位补发，圆屏 HUD 才不空。
        // #v 只更新车速数字，不触发固件导航页切换，待机发也无妨。
        if cruising || !navigating { ble.send("#v,\(kmh)") }
    }

    // MARK: - 搜索（高德输入提示）
    func search(_ text: String) {
        guard keyReady else { status = "请先在「设置 → 通用 → 高德 KEY」配置 Key"; return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        // 首次填 Key 后，实例可能是在无 Key 时建的哑实例：发请求前确保 Key/实例一致。
        ensureSearchAPI()
        guard let api = searchAPI else {
            status = "搜索服务不可用，请到「设置 → 高德 Key」重新保存一次"
            return
        }
        let req = AMapInputTipsSearchRequest()
        req.keywords = t
        if let g = hereGCJ { req.location = String(format: "%.6f,%.6f", g.lng, g.lat) }
        currentSearchReq = req
        status = "搜索中…"
        // 10 秒没有任何回执就提示重试，避免"点了没反应"永远停在搜索中。
        searchTimeout?.invalidate()
        searchTimeout = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
            guard let self = self, self.currentSearchReq === req else { return }
            self.currentSearchReq = nil
            self.hits = []
            self.status = "搜索没有响应，请检查网络或到「设置 → 高德 Key」重新保存后重试"
        }
        api.aMapInputTipsSearch(req)
    }

    fileprivate func tipsDone(_ req: AMapInputTipsSearchRequest?, _ resp: AMapInputTipsSearchResponse?) {
        // 只认当前这一次请求，避免上一个搜索的迟到结果覆盖新结果。
        guard let req, req === currentSearchReq else { return }
        searchTimeout?.invalidate(); searchTimeout = nil
        currentSearchReq = nil
        let tips = resp?.tips ?? []
        hits = tips.compactMap { tip in
            guard let p = tip.location else { return nil }   // 没有坐标的是联想词，跳过
            return SearchHit(name: tip.name ?? "", address: (tip.district ?? "") + (tip.address ?? ""),
                             lat: Double(p.latitude), lng: Double(p.longitude))
        }
        status = hits.isEmpty ? "没找到，换个说法试试" : "找到 \(hits.count) 个结果，点一个规划路线"
    }

    fileprivate func searchFail(_ req: Any?, _ error: NSError?) {
        if let req = req, let cur = currentSearchReq, req as? NSObject !== cur as? NSObject { return }
        searchTimeout?.invalidate(); searchTimeout = nil
        currentSearchReq = nil
        let code = error?.code ?? 0
        let bid = Bundle.main.bundleIdentifier ?? ""
        switch code {
        case 1008, 1009:
            status = "搜索失败(\(code))：Key 和 App 对不上。把 Key 服务平台设为「iOS 平台」、Bundle ID 填 \(bid)"
        case 1002, 1013:
            status = "搜索失败(\(code))：Key 无效，去「设置 → 通用 → 高德 KEY」重新配置"
        case 1004, 1010:
            status = "搜索失败(\(code))：这个 Key 今天的用量用完，明天再试"
        case 1003, 1012:
            status = "搜索失败(\(code))：Key 没有搜索权限，去高德控制台检查"
        default:
            status = "搜索失败：\(error?.localizedDescription ?? "未知错误")(\(code))"
        }
    }

    // MARK: - 途经点 / 历史
    func addWaypoint(_ h: SearchHit) {
        guard waypoints.count < 3 else { status = "途经点最多三个"; return }
        waypoints.append(h)
        status = "已添加 \(waypoints.count) 个途经点"
    }
    func clearWaypoints() { waypoints.removeAll() }
    private func remember(_ name: String) {
        var r = recent.filter { $0 != name }
        r.insert(name, at: 0)
        recent = Array(r.prefix(8))
        UserDefaults.standard.set(recent, forKey: "motopeek.recent")
    }

    // MARK: - 算路（摩托=高德网页真摩托路线；其它=高德驾车 SDK）
    func plan(_ hit: SearchHit) {
        guard keyReady else { status = "请先填写高德 Key"; return }
        destinationName = hit.name
        remember(hit.name)
        guard let end = AMapNaviPoint.location(withLatitude: CGFloat(hit.lat), longitude: CGFloat(hit.lng)) else {
            status = "目的地坐标无效"; return
        }
        // 高德 SDK 的经纬度入参一律是 GCJ-02（火星坐标），CLLocationManager 给的是 WGS-84。
        // 直接把 WGS-84 当起点喂给高德，车标会偏到几百米外；SDK 实时定位没到时，
        // 车标就一直停在这个错误起点上，看起来像"定位到别的地方"。
        var startGCJ = hereGCJ
        if startGCJ == nil, let fresh = loc.location,
           fresh.timestamp.timeIntervalSinceNow > -120, fresh.horizontalAccuracy >= 0 {
            startGCJ = RoutePlanner.wgsToGcj(fresh.coordinate.latitude, fresh.coordinate.longitude)
        }

        // 摩托车：高德 iOS SDK 没有独立摩托算路接口，用网页 getMotorRoutePlan 拿真摩托路线。
        // 抓不到（接口失效/需登录/无网）时回退到驾车算路，不让用户卡住。
        if motorcycle {
            planMotor(hit: hit, startGCJ: startGCJ, endGCJ: (hit.lat, hit.lng))
            return
        }

        var wps: [AMapNaviPoint] = []
        for w in waypoints {
            if let p = AMapNaviPoint.location(withLatitude: CGFloat(w.lat), longitude: CGFloat(w.lng)) { wps.append(p) }
        }
        // (多条路线, 躲避拥堵, 不走高速, 避免收费, 大车避开)
        let noHighway = avoidHighway
        let strategy = ConvertDrivingPreferenceToDrivingStrategy(true, true, noHighway, false, false)
        let m = AMapNaviDriveManager.sharedInstance()
        attachNavi()
        planGeneration += 1                 // 换目的地后，旧算路回调一律失效
        naviGeneration += 1                 // 同时作废旧行程的到达/位姿迟到回调
        naviCb.generation = naviGeneration
        finishing = true
        m.stopNavi()
        finishing = false
        cruising = false
        naviDataReceived = false
        let ok: Bool
        if let g = startGCJ,
           let start = AMapNaviPoint.location(withLatitude: CGFloat(g.lat), longitude: CGFloat(g.lng)) {
            ok = m.calculateDriveRoute(withStart: [start], end: [end], wayPoints: wps, drivingStrategy: strategy)
        } else {
            // 没有可靠定位时交给高德用自身缓存定位（SDK 内部已按 GCJ-02 处理）
            ok = m.calculateDriveRoute(withEnd: [end], wayPoints: wps, drivingStrategy: strategy)
        }
        routeOptions = []
        mapCoords = []
        destCoord = nil
        status = ok ? "正在规划高德路线…（含实时路况）" : "规划没能开始，请确认定位权限和 Key"
    }

    // MARK: - 高德 App 分享路线导入
    /// 从分享链接/文案还原路线。有坐标的走轨迹播放；只有起终点的按起终点重新算路。
    /// autoStart=true：粘贴导入成功后直接开跑（模拟导航跑完整路线），无需再点开始按钮。
    func importShare(_ text: String, autoStart: Bool = false) {
        status = "正在解析高德分享链接…"
        showShareNotice = false
        Task { [weak self] in
            guard let self = self else { return }
            let route = await AmapShare.resolve(text)
            await MainActor.run {
                guard let r = route else {
                    let msg = "没识别到路线。请在高德 App 规划好路线后点「分享 → 复制链接」，把整段链接粘贴进来（支持摩托/驾车/骑行）。"
                    self.status = msg
                    self.shareNotice = msg
                    self.showShareNotice = true
                    return
                }
                self.stopMotorPlayback()
                if r.points.count >= 2 {
                    // 有真实坐标：包装成 MotorRoute 走轨迹播放，完整保留原分享路线
                    let pts = r.points.map { MotorPoint(lat: $0.lat, lng: $0.lng) }
                    var cum = [Double](repeating: 0, count: pts.count)
                    for i in 1..<pts.count { cum[i] = cum[i-1] + MotorRoutes.distM(pts[i-1], pts[i]) }
                    let mr = MotorRoute(points: pts, steps: [MotorStep(instruction: "沿分享路线前进", action: "S", distance: r.distance, duration: r.timeS, end: pts.count-1)],
                                        distance: r.distance, duration: r.timeS, lights: r.lights,
                                        startName: r.startName, endName: r.endName,
                                        start: MotorPoint(lat: r.startLat, lng: r.startLng, name: r.startName),
                                        end: MotorPoint(lat: r.endLat, lng: r.endLng, name: r.endName), cum: cum)
                    self.motorRoutes = [mr]
                    // 分享路线是摩托类型时强制切到摩托模式，避免被当前车型开关带偏
                    let isMotorShare = r.kind.contains("摩托")
                    if isMotorShare { self.motorcycle = true }
                    self.routeOptions = [RouteOption(id: 1000, index: 1, label: "高德分享 · \(r.kind)",
                                                     seconds: r.timeS, meters: r.distance, lights: r.lights, toll: 0)]
                    self.selectedRouteIndex = 0
                    self.destinationName = r.endName
                    self.routeCoords = mr.coords
                    self.mapCoords = self.routeCoords
                    self.destCoord = self.routeCoords.last
                    self.activeRouteKey = "share-\(mr.id.uuidString)"
                    _ = MapFeeder.shared.onRoute(key: self.activeRouteKey, coords: self.routeCoords)
                    let kmText = r.distance >= 1000 ? "\(r.distance / 1000) 公里" : "\(r.distance) 米"
                    if autoStart {
                        // 一键粘贴导航：导入后直接开跑，不再要求点「开始导航」。
                        self.status = "已导入高德路线（\(r.kind)，\(kmText)），正在开始导航"
                        self.startSimulation()
                    } else {
                        let msg = "已导入高德分享路线（\(r.kind)，\(kmText)），点开始导航或模拟导航"
                        self.status = msg
                        self.shareNotice = msg
                        self.showShareNotice = true
                    }
                } else {
                    // 只有起终点：按起终点重新算路（摩托走网页，其它走 SDK）
                    let hit = SearchHit(name: r.endName, address: "", lat: r.endLat, lng: r.endLng)
                    if r.kind.contains("摩托") { self.motorcycle = true }
                    self.destinationName = r.endName
                    self.plan(hit)
                    let msg = "已读取分享起终点（\(r.endName)），正在重新规划\(r.kind)路线…"
                    self.status = msg
                    self.shareNotice = msg
                    self.showShareNotice = true
                }
            }
        }
    }

    /// 一键粘贴导航：读取剪贴板里的高德路线链接，直接导入并开始导航。
    /// 由 App 启动/回前台时调用；系统会在读取剪贴板时弹「想从高德地图粘贴」授权框。
    /// 同一链接 30 秒内不重复导入，避免每次回到前台都重跑。
    private var lastAutoPaste = ""
    private var lastAutoPasteAt = Date.distantPast
    func pasteAndGoFromClipboard() -> Bool {
        guard let s = UIPasteboard.general.string, AmapShare.looksLikeShare(s) else { return false }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t == lastAutoPaste, Date().timeIntervalSince(lastAutoPasteAt) < 30 { return false }
        lastAutoPaste = t
        lastAutoPasteAt = Date()
        importShare(t, autoStart: true)
        return true
    }

    // MARK: - 网页摩托路线：算路 + 轨迹播放
    /// 抓高德网页摩托路线（真摩托，能避禁摩区）。起点用定位，无定位时高德网页会按 IP 大致定位。
    private func planMotor(hit: SearchHit, startGCJ: (lat: Double, lng: Double)?, endGCJ: (lat: Double, lng: Double)) {
        planGeneration += 1
        let gen = planGeneration
        stopMotorPlayback()               // 清掉上一程摩托播放
        naviGeneration += 1
        naviCb.generation = naviGeneration
        routeOptions = []
        motorRoutes = []
        mapCoords = []
        destCoord = nil
        selectedRouteIndex = 0
        status = "正在规划摩托车路线…"
        let start = MotorPoint(lat: startGCJ?.lat ?? endGCJ.lat, lng: startGCJ?.lng ?? endGCJ.lng,
                               name: "当前位置")
        let end = MotorPoint(lat: endGCJ.lat, lng: endGCJ.lng, name: hit.name)
        let vias = waypoints.map { MotorPoint(lat: $0.lat, lng: $0.lng, name: $0.name) }
        Task { [weak self] in
            guard let self = self else { return }
            let routes: [MotorRoute]
            do {
                routes = try await MotorRoutes.load(start: start, end: end, vias: vias)
            } catch {
                await MainActor.run {
                    guard self.planGeneration == gen else { return }
                    // 网页接口不可用 → 回退到驾车算路（保持可用，不让用户卡住）
                    self.status = "摩托路线暂不可用（\(error.localizedDescription)），已改用驾车路线"
                    self.planFallbackDrive(hit: hit, startGCJ: startGCJ)
                }
                return
            }
            await MainActor.run {
                guard self.planGeneration == gen else { return }
                let top = Array(routes.prefix(3))
                guard !top.isEmpty else {
                    self.status = "高德没返回摩托路线，请换个目的地"
                    return
                }
                self.motorRoutes = top
                self.routeOptions = top.enumerated().map { i, r in
                    RouteOption(id: 1000 + i, index: i + 1,
                                label: i == 0 ? "推荐" : "方案\(i + 1)",
                                seconds: r.duration, meters: r.distance, lights: r.lights, toll: 0)
                }
                self.status = "找到 \(top.count) 条摩托车路线（含禁摩区规避），点一条开始"
                let coords = top[0].coords
                self.mapCoords = coords
                self.destCoord = coords.last
            }
        }
    }

    /// 摩托网页接口失败时的驾车算路兜底（复用原 SDK 逻辑）
    private func planFallbackDrive(hit: SearchHit, startGCJ: (lat: Double, lng: Double)?) {
        guard let end = AMapNaviPoint.location(withLatitude: CGFloat(hit.lat), longitude: CGFloat(hit.lng)) else { return }
        var wps: [AMapNaviPoint] = []
        for w in waypoints {
            if let p = AMapNaviPoint.location(withLatitude: CGFloat(w.lat), longitude: CGFloat(w.lng)) { wps.append(p) }
        }
        let strategy = ConvertDrivingPreferenceToDrivingStrategy(true, true, avoidHighway, false, false)
        let m = AMapNaviDriveManager.sharedInstance()
        attachNavi()
        finishing = true; m.stopNavi(); finishing = false
        cruising = false; naviDataReceived = false
        let ok: Bool
        if let g = startGCJ, let start = AMapNaviPoint.location(withLatitude: CGFloat(g.lat), longitude: CGFloat(g.lng)) {
            ok = m.calculateDriveRoute(withStart: [start], end: [end], wayPoints: wps, drivingStrategy: strategy)
        } else {
            ok = m.calculateDriveRoute(withEnd: [end], wayPoints: wps, drivingStrategy: strategy)
        }
        status = ok ? "正在规划驾车路线…（含实时路况）" : "规划没能开始，请确认定位权限和 Key"
    }

    /// 摩托路线按坐标播放：仿官方 WebMotorSession.render，复用 MapFeeder/BleLink 发圆屏协议。
    private func startMotorPlayback(simulate: Bool) {
        guard routeOptions.indices.contains(selectedRouteIndex),
              motorRoutes.indices.contains(selectedRouteIndex) else { return }
        let route = motorRoutes[selectedRouteIndex]
        guard route.points.count >= 2 else { status = "摩托路线坐标不足"; return }
        stopMotorPlayback()
        pendingNaviStart = nil
        motorGeneration += 1
        let gen = motorGeneration
        motorRoute = route
        motorCum = route.cum
        motorProgress = 0
        motorStepIndex = 0
        motorArrived = false
        motorLastTick = Date()
        lastMotorBleAt = .distantPast        // 首帧立刻把车标 + #p 推给两端
        motorLastDir = ""; motorRoadSent = ""; motorFooterSent = ""
        motorSpokenStep = -1
        // 清掉上一程 SDK 导航残留的外推锚点：否则即使 tickFn 不再发位姿，
        // 旧的 poseAnchor 也可能在其它路径把圆屏车标带偏。摩托位姿只认路线插值点。
        poseAnchor = nil
        poseAnchorAt = .distantPast
        speedMps = 0; baseDist = 0
        simulating = simulate
        motorUseGPS = !simulate
        motorGpsKmh = simulate ? simSpeed : 0
        motorGpsHeading = 0
        motorNavigating = true
        navigating = true
        status = simulate ? "摩托模拟导航 · \(simSpeed) km/h" : "摩托导航中（GPS 轨迹）"
        showArrived = false
        showNaviScreen = true
        naviDataReceived = true
        naviInfoReceived = true
        naviRemainLights = route.lights
        naviRemainMeters = route.distance
        naviRemainSeconds = route.duration
        let total = route.duration
        let hh = (total / 3600) % 24, mm = (total / 60) % 60
        naviETA = String(format: "%02d:%02d", hh, mm)
        UIApplication.shared.isIdleTimerDisabled = true
        ble.send("C")
        MapFeeder.shared.primeFrame(lat: route.points[0].lat, lng: route.points[0].lng)
        _ = MapFeeder.shared.onRoute(key: "motor-\(route.id.uuidString)", coords: route.coords)
        MapFeeder.shared.start()
        motorRender(route: route, at: 0)
        // v1.0.35：手机车标原本 0.4s 才换一个坐标，看着就是「一帧一帧往前蹦」。
        // 这里把位姿推进提到 0.06s（约 16Hz），手机地图连续移动；
        // BLE #p 在 motorRender 里仍按 0.35s 节流，圆屏固件继续靠 predictPose 推算，
        // 不增加链路负担，也避免重发把 #p 挤掉。
        let interval = 0.06
        motorTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self = self, self.motorGeneration == gen, self.navigating, !self.simulationPaused else { return }
            if self.motorUseGPS { return }   // 真·摩托导航由系统定位推进，Timer 只服务模拟
            let now = Date()
            let dt = min(2.0, max(0, now.timeIntervalSince(self.motorLastTick)))
            self.motorLastTick = now
            let speed = Double(self.simSpeed) / 3.6
            self.motorProgress = min(route.totalMeters, self.motorProgress + speed * dt)
            self.motorRender(route: route, at: self.motorProgress)
            if self.motorProgress >= route.totalMeters - 1 {
                self.motorFinish()
            }
        }
    }

    /// 摩托播放每帧：算位置/朝向/转向距离，发与驾车 SDK 相同的圆屏协议。
    private func motorRender(route: MotorRoute, at distance: Double) {
        let cum = route.cum
        guard cum.count == route.points.count, route.points.count >= 2 else { return }
        // 车标位置：同 MotoNav RouteShape.at，按累计米数在折线点之间插值，
        // 不再直接取稀疏的 route.points[i]（那是「数字顺、箭头几秒一跳」的根因）。
        let p = route.at(distance)
        // 朝向取前方固定 20 米的插值点：不受折线点疏密影响，长直线段也不会跳朝向。
        let ahead = route.at(distance + 20)
        let dLat = ahead.lat - p.lat
        let eastWest = (ahead.lng - p.lng) * cos(p.lat * .pi / 180)
        let heading: Double
        if hypot(eastWest, dLat) < 1e-7 {
            heading = myHeading          // 终点附近没有前方点了，保持上一帧朝向
        } else {
            heading = atan2(eastWest, dLat) * 180 / .pi
        }
        let kmh = motorUseGPS ? motorGpsKmh : (simulationPaused ? 0 : simSpeed)
        let shownHeading = motorUseGPS ? motorGpsHeading : heading
        naviSpeedKmh = kmh
        myHeading = shownHeading
        myCoord = CLLocationCoordinate2D(latitude: p.lat, longitude: p.lng)
        // v1.0.35：手机车标每 0.06s 换一个插值坐标（连续向前）；BLE 位姿/指令仍
        // 0.35s 一次。圆屏固件本来就用 predictPose 按车速连续推算，发太密只会
        // 让大包重发挤掉 #p；这里的节流把「手机丝滑」和「圆屏稳定」解耦。
        let bleNow = Date()
        let sendBle = bleNow.timeIntervalSince(lastMotorBleAt) >= 0.35
        if sendBle {
            lastMotorBleAt = bleNow
            MapFeeder.shared.onLocation(lat: p.lat, lng: p.lng, bearing: shownHeading, kmh: kmh)
        }

        // 当前分段与转向距离
        while motorStepIndex < route.steps.count - 1, distance + 2 >= cum[min(route.steps[motorStepIndex].end, cum.count - 1)] {
            motorStepIndex += 1
        }
        let step = route.steps[motorStepIndex]
        let endIdx = min(step.end, cum.count - 1)
        let stepEnd = cum[endIdx]
        let prevEndIdx = motorStepIndex > 0 ? route.steps[motorStepIndex - 1].end : 0
        let stepStart = cum[max(0, prevEndIdx)]
        let span = max(1, stepEnd - stepStart)
        let fracRaw = (stepEnd - distance) / span
        let frac = min(1.0, max(0.0, fracRaw))
        let dist: Int
        if step.distance > 0 {
            dist = Int((Double(step.distance) * frac).rounded())
        } else {
            dist = max(0, Int(stepEnd - distance))
        }
        let remainRaw = route.totalMeters - distance
        let remain = max(0, Int(remainRaw))
        let denom = max(1, route.distance)
        let remainRatio = Double(remain) / Double(denom)
        let remainSec = Int(Double(route.duration) * remainRatio)

        // 转向方向串：action 映射成圆屏方向码
        let dir = Self.motorDirCode(step.action)
        naviTurnDir = dir
        naviTurnMeters = dist
        naviInstruction = step.instruction.isEmpty ? "沿当前道路行驶" : step.instruction
        naviRemainMeters = remain
        naviRemainSeconds = remainSec
        // DateFormatter 每帧新建很贵；全局缓存一个（HH:mm），避免模拟导航时反复分配。
        let ef = Self.hhmmFormatter
        let now = Date()
        naviETA = ef.string(from: now.addingTimeInterval(Double(remainSec)))
        let remainLabel: String
        if remain >= 1000 {
            remainLabel = String(format: "%.1fkm", Double(remain) / 1000.0)
        } else {
            remainLabel = "\(remain)m"
        }
        remainText = "剩余 \(remainLabel)"

        let etaDate = now.addingTimeInterval(Double(remainSec))
        let etaText = ef.string(from: etaDate)
        let hm = etaText.split(separator: ":").map { Int($0) ?? 0 }
        var hhmm = 0
        if hm.count >= 2 { hhmm = hm[0] * 100 + hm[1] }
        // TextImage.render 很贵（要生成位图），高频帧绝不能跑；整块 BLE 指令跟 #p 同频。
        if sendBle {
            ble.send("#v,\(kmh)")
            let guide = "\(dir),\(dist)"
            if guide != motorLastDir { motorLastDir = guide; ble.send(guide) }
            // v1.0.36：摩托导航之前完全没有语音播报，导航页「静音」按钮等于空转
            // （speak 只在高德 SDK 的 playNaviSoundString 回调里被调用）。
            // 进入新分段且距路口 300m 内播报一次，受 voiceMuted 控制。
            if motorSpokenStep != motorStepIndex, dist <= 300, !step.instruction.isEmpty {
                motorSpokenStep = motorStepIndex
                speak("前方 \(dist) 米，\(step.instruction)")
            }
            let trip = "#e,\(remain),\(hhmm),\(route.lights)"
            if trip != lastTrip { lastTrip = trip; ble.send(trip) }
            if naviInstruction != motorRoadSent {
                motorRoadSent = naviInstruction
                if let img = TextImage.render(String(naviInstruction.prefix(160)), maxW: 290, size: 26, minSize: 18) {
                    ble.sendImage(slot: 0, w: img.w, h: img.h, data: img.data)
                }
            }
            let footer = String(format: "%@ · %02d:%02d到达 · %d个红绿灯",
                                remainLabel, hhmm / 100, hhmm % 100, route.lights)
            if footer != motorFooterSent {
                motorFooterSent = footer
                if let img = TextImage.render(footer, maxW: 240, size: 19, minSize: 15) {
                    ble.sendImage(slot: 1, w: img.w, h: img.h, data: img.data)
                }
            }
        }
    }

    /// 真·摩托导航：系统 GPS 把车标投影到摩托路线折线上，再复用同一套圆屏协议。
    private func motorOnRealLocation(_ loc: CLLocation) {
        guard let route = motorRoute, motorUseGPS, navigating, !simulationPaused else { return }
        let g = RoutePlanner.wgsToGcj(loc.coordinate.latitude, loc.coordinate.longitude)
        let projected = motorProject(lat: g.lat, lng: g.lng, on: route)
        if projected >= 0 {
            motorProgress = min(route.totalMeters, projected)
            motorGpsKmh = max(0, Int((loc.speed < 0 ? 0 : loc.speed) * 3.6))
            if loc.course >= 0 { motorGpsHeading = loc.course }
            motorRender(route: route, at: motorProgress)
            if motorProgress >= route.totalMeters - 20 { motorFinish() }
        }
    }

    /// 把 GCJ-02 位置投影到折线，返回沿路线已走米数；离路线太远返回 -1。
    private func motorProject(lat: Double, lng: Double, on route: MotorRoute) -> Double {
        guard route.points.count >= 2 else { return -1 }
        let latRad = lat * .pi / 180
        let kx = cos(latRad)
        var bestD2 = Double.greatestFiniteMagnitude
        var bestAt = -1.0
        for i in 1..<route.points.count {
            let a = route.points[i - 1], b = route.points[i]
            let segLat = b.lat - a.lat, segLng = (b.lng - a.lng) * kx
            let denom = segLat * segLat + segLng * segLng
            let dy = lat - a.lat, dx = (lng - a.lng) * kx
            let t = denom > 0 ? min(1.0, max(0.0, (dy * segLat + dx * segLng) / denom)) : 0
            let pLat = a.lat + t * (b.lat - a.lat)
            let pLng = a.lng + t * (b.lng - a.lng)
            let eLat = lat - pLat, eLng = (lng - pLng) * kx
            let d2 = eLat * eLat + eLng * eLng
            if d2 < bestD2 {
                bestD2 = d2
                bestAt = route.cum[i - 1] + t * (route.cum[i] - route.cum[i - 1])
            }
        }
        return bestD2 < 0.02 * 0.02 ? bestAt : -1   // 离路线超过约 2km 不跳点
    }

    /// 高德转向 action → 圆屏方向码（与 SDK pushGuidance 同一套）
    private static func motorDirCode(_ action: String) -> String {
        if action.contains("掉头") { return "T" }
        if action.contains("右") { return "R" }
        if action.contains("左") { return "L" }
        return "S"
    }

    private func motorFinish() {
        motorArrived = true
        stopMotorPlayback()
        ble.send("A,0")
        showArrived = true
        status = "已到达目的地（摩托路线）"
        let gen = motorGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self = self, self.motorGeneration == gen else { return }
            self.ble.send("C")
            self.showNaviScreen = false
            self.showArrived = false
        }
    }

    private func stopMotorPlayback() {
        motorTimer?.invalidate(); motorTimer = nil
        motorGeneration += 1
        if motorRoute != nil { UIApplication.shared.isIdleTimerDisabled = false }
        motorRoute = nil
        motorCum = []
        motorUseGPS = false
        motorNavigating = false
    }

    /// 算路成功回调 → 提取最多 3 条方案
    fileprivate func routeDone() {
        if Date().timeIntervalSince(lastRouteDoneAt) < 0.5 { return }
        lastRouteDoneAt = Date()
        let m = AMapNaviDriveManager.sharedInstance()
        // 同 MotoNav routeDone：导航中的偏航/拥堵重算只收起提示条，
        // 绝不在这里重置方案列表或重新 selectNaviRoute，否则会把正在跑的路线改掉。
        if navigating || finishing {
            status = "路线已重新规划"
            sendRerouteEnd()
            return
        }
        guard let routes = m.naviRoutes, !routes.isEmpty else { status = "规划失败：没有路线"; return }
        let ids = (m.naviRouteIDs ?? []).map { $0.intValue }
            .filter { routes[NSNumber(value: $0)] != nil }
        var opts: [RouteOption] = []
        for (i, id) in (ids.isEmpty ? [m.naviRouteID] : ids).prefix(3).enumerated() {
            guard let r = routes[NSNumber(value: id)] else { continue }
            let label = r.routeLabels?.first(where: { !$0.content.isEmpty })?.content ?? (i == 0 ? "推荐" : "方案\(i + 1)")
            opts.append(RouteOption(id: id, index: i + 1, label: label,
                                    seconds: Int(r.routeTime), meters: Int(r.routeLength),
                                    lights: Int(r.routeTrafficLightCount), toll: Int(r.routeTollCost)))
        }
        guard !opts.isEmpty else { status = "规划失败，请重试"; return }
        routeOptions = opts
        selectedRouteIndex = 0
        status = "找到 \(opts.count) 条高德路线，点一条开始"
        sendRerouteEnd()   // 重算完成：收起圆屏"重新规划中"提示条
        selectRoute(0)
    }

    fileprivate func routeFail(_ error: NSError?) {
        let why = "\(error?.localizedDescription ?? "未知原因")(\(error?.code ?? 0))"
        if navigating || finishing {
            status = "重新规划失败：\(why)"
            sendRerouteEnd()               // 不能让圆屏一直停在「重新规划中」
            return
        }
        status = "路线规划失败：\(why)"
    }

    /// 选中方案：高德引擎选路 + 保存完整折线给内嵌地图和圆屏
    func selectRoute(_ i: Int) {
        guard routeOptions.indices.contains(i) else { return }
        selectedRouteIndex = i
        // 摩托路线：坐标来自网页，不走 SDK 选路；直接更新内嵌地图与圆屏预览。
        if routeOptions[i].isMotor, motorRoutes.indices.contains(i) {
            let r = motorRoutes[i]
            routeCoords = r.coords
            mapCoords = routeCoords
            destCoord = routeCoords.last
            steps = r.steps.prefix(6).map { $0.instruction.isEmpty ? $0.action : $0.instruction }
            activeRouteKey = "motor-\(r.id.uuidString)"
            _ = MapFeeder.shared.onRoute(key: activeRouteKey, coords: routeCoords)
            return
        }
        let m = AMapNaviDriveManager.sharedInstance()
        _ = m.selectNaviRoute(withRouteID: routeOptions[i].id)
        if let r = m.naviRoute {
            routeCoords = r.routeCoordinates.map {
                CLLocationCoordinate2D(latitude: Double($0.latitude), longitude: Double($0.longitude))
            }
            mapCoords = routeCoords
            destCoord = routeCoords.last
            let first = r.routeLabels?.first(where: { !$0.content.isEmpty })?.content
            steps = (first.map { ["全程 \($0)"] } ?? []) + ["高德实时路况已应用"]
        }
        // NavBase 的路线来自 'M' type=2 bulk（米制差分折线），圆屏按同一米制坐标系贴路网画洋红线。
        // 用路线 id + 点数做 key，重选/重算路时自动重发。
        // 注意：这里不发 #p 位姿——否则圆屏会在用户还没点导航时就提前跳进导航页。
        // onRoute 内部会用路线首点自举 frame，路线包本身可以正常打包。
        activeRouteKey = "\(routeOptions[i].id)-\(routeCoords.count)"
        _ = MapFeeder.shared.onRoute(key: activeRouteKey, coords: routeCoords)
    }

    // MARK: - 模拟导航（SDK 引擎沿真实路线跑完整程）
    func startSimulation() {
        guard keyReady else { status = "请先填写高德 Key"; return }
        guard !routeOptions.isEmpty else { status = "请先搜索目的地并选一条路线"; return }
        if routeOptions[selectedRouteIndex].isMotor { startMotorPlayback(simulate: true); return }
        startNavi(emulate: true)
    }
    func startRealNavigation() {
        guard keyReady else { status = "请先填写高德 Key"; return }
        guard !routeOptions.isEmpty else { status = "请先搜索目的地并选一条路线"; return }
        if routeOptions[selectedRouteIndex].isMotor { startMotorPlayback(simulate: false); return }
        startNavi(emulate: false)
    }

    private func startNavi(emulate: Bool) {
        guard routeOptions.indices.contains(selectedRouteIndex) else {
            status = "请先搜索目的地并选一条路线"; return
        }
        let m = AMapNaviDriveManager.sharedInstance()
        attachNavi()
        naviGeneration += 1
        naviCb.generation = naviGeneration
        finishing = true          // 先屏蔽 stopNavi 可能同步触发的结束回调
        m.stopNavi()
        if routeOptions.indices.contains(selectedRouteIndex) {
            _ = m.selectNaviRoute(withRouteID: routeOptions[selectedRouteIndex].id)
        }
        finishing = false
        ble.send("C")                       // NavBase：清掉上一程并回到待机
        let opt = routeOptions[selectedRouteIndex]
        simulating = emulate
        navigating = true
        showArrived = false                 // 清掉上一程残留的到达卡片，避免新程一进来就是"已到达"
        naviStartAt = Date()                // 看门狗起点
        // 室内无系统 GPS 时 frame/pose 还没建立，onRoute()/start() 会被 guard 丢弃。
        // 用算路结果里已知的 GCJ-02 起点先预热，路线/底图/位姿首包就能立刻发出，
        // 不必等 SDK 回调（模拟器首帧 coordinate 常为空）。
        if let first = routeCoords.first {
            MapFeeder.shared.primeFrame(lat: first.latitude, lng: first.longitude)
        }
        // 真实光栅底图 + 真实路线折线：不依赖 SDK 首个回调
        activeRouteKey = "\(opt.id)-\(routeCoords.count)"
        _ = MapFeeder.shared.onRoute(key: activeRouteKey, coords: routeCoords)
        MapFeeder.shared.start()
        let ef0 = DateFormatter(); ef0.dateFormat = "HH:mm"
        let hhmm = ef0.string(from: Date().addingTimeInterval(Double(opt.seconds)))
            .split(separator: ":").map { Int($0) ?? 0 }
        naviRemainLights = max(0, opt.lights)
        ble.send("#e,\(opt.meters),\(hhmm[0] * 100 + hhmm[1]),\(naviRemainLights)")
        ble.send("#v,0")
        // 关键：AMapNaviDriveView 在 fullScreenCover 创建时才注册 data representative。
        // 若这里直接 startNavi，视图还没订阅，手机端只剩底图 + HUD，没有路线和车标。
        pendingNaviStart = (emulate, opt)
        status = emulate ? "正在准备模拟导航…" : "正在准备导航…"
        // 算路结果本身是真实数据：先填 HUD 的剩余里程/耗时/ETA，
        // 避免 SDK 首帧 updateNaviInfo 未到（室内无 GPS 定位）时顶卡全是「—」。
        // 之后 onNaviInfo 每秒覆盖为实时值；没有定位数据时保持全程值不虚报递减。
        // 清掉上一程 HUD 残留，避免第二程开头显示旧路名/旧转向/旧车速
        naviTurnDir = "S"; naviTurnMeters = -1; naviInstruction = ""; naviSpeedKmh = 0
        naviInfoReceived = false
        naviDataReceived = false
        naviRemainMeters = opt.meters
        naviRemainSeconds = opt.seconds
        let ef = DateFormatter(); ef.dateFormat = "HH:mm"
        naviETA = ef.string(from: Date().addingTimeInterval(Double(opt.seconds)))
        if naviInstruction.isEmpty {
            naviInstruction = destinationName.isEmpty ? "沿 \(opt.label) 路线行驶" : "前往 \(destinationName)"
        }
        pushGuidance(dist: 999)               // 首帧就有方向串 + #e，橙环/HUD 状态自洽
        showNaviScreen = true                 // 先弹出导航页，等 driveView 注册后再 commit
    }

    /// PeekNaviScreen.onAppear 调用：此时 AMapNaviDriveView 已成为 data representative，
    /// 再启动 SDK 导航，手机端才能看到真实路线折线与车标。
    func commitPendingStart() {
        guard let pending = pendingNaviStart, showNaviScreen, navigating else { return }
        pendingNaviStart = nil
        let m = AMapNaviDriveManager.sharedInstance()
        attachNavi()
        let ok: Bool
        if pending.emulate {
            m.setEmulatorNaviSpeed(Int32(simSpeed))
            ok = m.startEmulatorNavi()
        } else {
            ok = m.startGPSNavi()
        }
        if !ok {
            simulating = false; navigating = false
            showNaviScreen = false
            status = "导航没能开始，请确认已选路线、定位与 Key"
            ble.send("C")
            MapFeeder.shared.stop()
            return
        }
        ble.send("S,999")                     // 直行、离路口很远：切圆屏进导航页但不触发橙环
        status = pending.emulate ? "模拟导航中 · \(simSpeed) km/h（跑完整路线）" : "导航中（高德实时路况）"
        tick?.invalidate()
        // 0.25s 一帧：位姿推算/圆屏 #p 更平滑，减少车标"几秒跳一下"的顿挫。
        tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tickFn() }
    }

    /// 两次 SDK 回调之间按车速推算剩余距离，圆屏数字更顺
    private func tickFn() {
        // v1.0.32：摩托导航的车标位姿只由 motorRender（路线插值点）这一路发 #p。
        // tickFn 原本按旧 poseAnchor 做直线外推，和 motorRender 交替发 #p，
        // 两个位置源叠加 → 圆屏车标「不定时偏移一下又回来」（外推点越跑越偏，
        // 插值点又把它拉回路线）。摩托导航期间必须让 tickFn 只做距离推算、绝不发位姿。
        if motorNavigating { return }
        // 看门狗：SDK 接受了启动但首帧一直不来才退回，避免导航页永久卡住。
        // 放宽到 30 秒：模拟导航/室内无 GPS 时首帧诱导回调可能较慢，
        // 太短会误杀正常导航（表现为"点模拟导航十几秒就闪退回选择页"）。
        // 修复 DataRepresentative 注册后 onNaviInfo 会正常到达，此看门狗仅作极端兜底。
        if navigating, !finishing, !naviDataReceived,
           Date().timeIntervalSince(naviStartAt) > 30 {
            finish("导航数据超时，请检查定位或改用模拟导航")
            return
        }
        guard navigating, !finishing, !simulationPaused, speedMps > 0.5, baseDist > 0 else { return }
        let el = Date().timeIntervalSince(baseAt)
        if el < 1.2 {
            pushGuidance(dist: max(0, Int(Double(baseDist) - speedMps * el)))
        }
        // 圆屏位姿高频推算：高德 onNaviLocation 约 3 秒才回调一次，单靠它推 #p
        // 会让圆屏车标 3 秒跳一下。这里在两次回调之间按速度/航向外推，0.25 秒一帧。
        guard let anchor = poseAnchor else { return }
        let since = Date().timeIntervalSince(poseAnchorAt)
        // 超过 4 秒没收到真实回调（高德卡住/后台），不再无限外推，等回调复位。
        guard since > 0, since < 4 else { return }
        // 模拟导航用设定车速（比 3 秒旧回调更准），真导航用高德实测速度。
        let moveMps = simulating ? Double(simSpeed) / 3.6 : speedMps
        let traveled = moveMps * since
        let h = poseAnchorHeading * .pi / 180
        let dLat = cos(h) * traveled / 111320.0
        let dLng = sin(h) * traveled / (111320.0 * max(0.2, cos(anchor.latitude * .pi / 180)))
        let estLat = anchor.latitude + dLat
        let estLng = anchor.longitude + dLng
        // 推算位置只更新地图/圆屏显示，不覆盖 myCoord 的真实定位语义。
        let shownKmh = simulating ? simSpeed : poseAnchorKmh
        MapFeeder.shared.onLocation(lat: estLat, lng: estLng,
                                    bearing: poseAnchorHeading, kmh: shownKmh)
    }

    // MARK: - 巡航（地图 + 车速，无路线）
    func startCruise() {
        guard keyReady else { status = "请先填写高德 Key"; return }
        cruising = true
        ble.send("C")
        ble.send("#z,1")                    // NavBase 巡航：inNav=true 且隐藏路线/终点
        MapFeeder.shared.start()            // 巡航也准备当前位置光栅底图
        status = "巡航中：圆屏显示当前位置罪恶都市光栅地图与车速"
    }
    func stopCruise() { cruising = false; end() }

    func stopSimulation() { finish("模拟已停止") }

    func end() {
        let wasMotor = motorRoute != nil
        stopMotorPlayback()
        finish("导航已结束")
        ble.send("#z,0")
        MapFeeder.shared.clearRoute()
        MapFeeder.shared.stop()
        mapCoords = []; routeCoords = []; destCoord = nil
        routeOptions = []; motorRoutes = []; steps = []
        selectedRouteIndex = 0
        if wasMotor { ble.send("C") }
    }

    /// SDK 到达/模拟结束回调入口：generation 必须等于当前这一程，
    /// 否则是上一程 stopNavi 的迟到回调，绝不能结算成「已到达目的地」。
    fileprivate func finishFromCallback(_ msg: String, gen: Int) {
        // 必须是真跑过（首帧已到）的这一程才算到达；stopNavi 的迟到伪回调一律丢弃，
        // 否则刚进导航页就会误判"已到达"，导航页卡住不退。
        guard navigating, gen == naviGeneration, naviDataReceived else { return }
        finish(msg)
    }

    fileprivate func finish(_ msg: String) {
        guard !finishing else { return }
        if motorRoute != nil { stopMotorPlayback() }   // 摩托轨迹播放也要停
        finishing = true
        simulating = false
        navigating = false
        simulationPaused = false
        naviInfoReceived = false
        naviDataReceived = false
        poseAnchor = nil; poseAnchorAt = .distantPast
        speedMps = 0; baseDist = 0
        naviLaneImage = nil; naviCrossImage = nil
        clearLaneOverlay(); clearCameraOverlay()
        let arrived = msg.contains("到达")
        if arrived {
            showArrived = true              // 保留导航界面显示「已到达目的地」卡片
        } else {
            showNaviScreen = false
        }
        tick?.invalidate(); tick = nil
        pendingNaviStart = nil
        AMapNaviDriveManager.sharedInstance().stopNavi()   // 可能同步触发结束回调，finishing 挡重入
        if arrived {
            ble.send("A,0")                 // NavBase 的到达特效由方向串 "A" 触发
            let gen = naviGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self = self, self.naviGeneration == gen, !self.navigating else { return }
                self.ble.send("C")
                self.showArrived = false
                self.showNaviScreen = false   // 到达卡片展示后自动收起，不留导航页空壳
            }
        } else {
            ble.send("C")
        }
        MapFeeder.shared.stop()
        status = msg
        finishing = false
    }

    /// 到达卡片上的「返回首页」：收起导航界面
    func dismissArrival() {
        showArrived = false
        showNaviScreen = false
    }

    // MARK: - 导航界面控制（与 MotoNav 的更多菜单一致）
    func toggleSimulationPause() {
        guard navigating, simulating else { return }
        simulationPaused.toggle()
        if motorRoute != nil {                 // 摩托轨迹播放：暂停只是停推进，Timer 里已判断
            motorLastTick = Date()
            return
        }
        if simulationPaused {
            speedMps = 0                       // 暂停期间不再按车速往前推算距离
            AMapNaviDriveManager.sharedInstance().pauseNavi()
        } else { AMapNaviDriveManager.sharedInstance().resumeNavi() }
    }
    func cycleSimulationSpeed() {
        guard navigating, simulating else { return }
        let speeds = [60, 100, 120]
        simSpeed = speeds[((speeds.firstIndex(of: simSpeed) ?? -1) + 1 + speeds.count) % speeds.count]
        if motorRoute != nil { return }         // 摩托播放 speed 从 simSpeed 读，无需 SDK
        AMapNaviDriveManager.sharedInstance().setEmulatorNaviSpeed(Int32(simSpeed))
    }
    /// 高德推送的导航语音（sound 回调），静音时只丢弃不播
    fileprivate func speak(_ text: String?) {
        guard !voiceMuted, let t = text, !t.isEmpty else { return }
        if speech.isSpeaking { speech.stopSpeaking(at: .immediate) }
        let u = AVSpeechUtterance(string: t)
        u.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        speech.speak(u)
    }
    /// 车道信息 / 路口放大图（MotoNav 同款回调，供 HUD 自绘）
    /// 车道/测速图标撤销：官方发送 #j/#k 清掉圆屏残留叠加层
    func clearLaneOverlay() {
        naviLaneImage = nil
        if lastLaneMsg != "#j" { lastLaneMsg = "#j"; ble.send("#j") }
    }
    func clearCameraOverlay() {
        if lastCamMsg != "#k" { lastCamMsg = "#k"; ble.send("#k") }
    }

    /// 官方车道码：每车道两位十六进制（背景 + 推荐），与固件 #j 解析对应
    fileprivate func onLanes(back: String, select: String) {
        let bg = back.split(separator: "|").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 255 }
        let fr = select.split(separator: "|").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 255 }
        let n = min(bg.firstIndex(of: 255) ?? bg.count, 8)
        naviLaneImage = n > 0 ? CreateLaneInfoImageWithLaneInfo(back, select) : nil
        var hex = ""
        for i in 0..<n {
            let a = (0...14).contains(bg[i]) ? bg[i] : 15
            let b = i < fr.count && (0...14).contains(fr[i]) ? fr[i] : 15
            hex += String(a, radix: 16) + String(b, radix: 16)
        }
        let msg = n > 0 ? "#j,\(hex)" : "#j"
        if msg != lastLaneMsg { lastLaneMsg = msg; ble.send(msg) }
    }

    /// 官方电子眼：1 公里内画到小地图（#c），按车速留 20 秒提前量跟踪测速牌（#k）
    static func camIcon(_ type: Int) -> Int {
        [0: 2, 1: 1, 2: 3, 3: 4, 4: 5, 5: 6, 6: 7, 8: 8, 9: 9, 10: 10, 11: 11][type] ?? 0
    }
    fileprivate func updateCameras(_ list: [AMapNaviCameraInfo]) {
        var best: AMapNaviCameraInfo?
        let range = min(1000, max(500, Int(Double(naviSpeedKmh) / 3.6 * 20)))
        var pts: [(x: Int, y: Int, spd: Int, icon: Int)] = []
        for c in list {
            if c.cameraSpeed > 0, c.distance >= 0, c.distance <= range,
               (best == nil || c.distance < best!.distance) { best = c }
            if c.distance >= 0, c.distance <= 1000, let p = c.coordinate,
               let fp = MapFeeder.shared.toFrame(Double(p.latitude), Double(p.longitude)) {
                pts.append((fp.x, fp.y, max(0, Int(c.cameraSpeed)), Self.camIcon(Int(c.cameraType.rawValue))))
            }
        }
        var msg = "#c"
        if let fid = MapFeeder.shared.frame?.id, !pts.isEmpty {
            msg += ",\(fid)"
            for p in pts.prefix(10) { msg += ",\(p.x),\(p.y),\(p.spd),\(p.icon)" }
        }
        if msg != lastCamMsg { lastCamMsg = msg; ble.send(msg) }
        if let b = best {
            let speedMsg = "#k,\(max(0, Int(b.cameraSpeed))),\(max(0, Int(b.distance)))"
            if speedMsg != lastSpeedCamMsg { lastSpeedCamMsg = speedMsg; ble.send(speedMsg) }
        } else if list.isEmpty {
            clearCameraOverlay()
        }
    }

    // MARK: - SDK 回调 → 圆屏协议
    fileprivate func onNaviInfo(_ n: AMapNaviInfo?) {
        guard let n = n, navigating, !finishing else { return }
        let dir = RoutePlanner.iconToDir(Int(n.iconType.rawValue))
        lastDir = dir
        if let road = n.currentRoadName, !road.isEmpty {
            lastInstruction = "沿 \(road) 行驶"
        } else if let next = n.nextRoadName, !next.isEmpty {
            lastInstruction = "进入 \(next)"
        }
        baseDist = Int(n.segmentRemainDistance)
        baseAt = Date()
        remainSeconds = Int(n.routeRemainTime)
        let remain = Int(n.routeRemainDistance)
        remainText = remain >= 1000 ? String(format: "%.1fkm", Double(remain) / 1000) : "\(remain)m"
        // 同步给导航页 HUD（导航数据已达：诱导或位姿任一即可）
        naviInfoReceived = true
        naviDataReceived = true
        naviTurnDir = dir
        naviTurnMeters = Int(n.segmentRemainDistance)
        naviInstruction = lastInstruction
        naviRemainMeters = remain
        naviRemainSeconds = remainSeconds
        naviRemainLights = max(0, Int(n.routeRemainTrafficLightCount))
        let ef = Self.hhmmFormatter
        naviETA = ef.string(from: Date().addingTimeInterval(Double(remainSeconds)))
        // 路线变化（偏航重算 / 换方案）时重发 type=2 折线
        let m = AMapNaviDriveManager.sharedInstance()
        if let r = m.naviRoute {
            let rk = "\(m.naviRouteID):\(r.routeUID):\(r.routeLength)"
            if rk != lastRouteKey {
                let coords = r.routeCoordinates.map {
                    CLLocationCoordinate2D(latitude: Double($0.latitude), longitude: Double($0.longitude))
                }
                if MapFeeder.shared.onRoute(key: rk, coords: coords) {
                    lastRouteKey = rk
                    // 关键：同步权威路线，否则 onNaviLocation 的兜底会用旧 key 把新路线覆盖掉。
                    activeRouteKey = rk
                    routeCoords = coords
                    sendRerouteEnd()        // 新路线已生效，收起「重新规划中」提示条
                }
            }
        }
        pushGuidance(dist: Int(n.segmentRemainDistance))
    }

    fileprivate func onNaviLocation(_ l: AMapNaviLocation?) {
        guard let l = l, navigating, !finishing else { return }
        // 与 MotoNav 一致：AMapNaviLocation.speed 单位 km/h
        naviDataReceived = true
        naviInfoReceived = true   // 位姿也是真实导航数据，不再让「等待高德导航数据」误报
        let kmh = max(0, Int(l.speed))
        speedMps = simulationPaused ? 0 : Double(kmh) / 3.6
        naviSpeedKmh = kmh
        ble.send("#v,\(kmh)")
        if let c = l.coordinate {
            let car = CLLocationCoordinate2D(latitude: Double(c.latitude), longitude: Double(c.longitude))
            myCoord = car
            // 重置推算锚点：以高德吸附到路线的真实位置为准，纠正两次回调间的外推漂移。
            poseAnchor = car
            poseAnchorAt = Date()
            poseAnchorHeading = Double(l.heading)
            poseAnchorKmh = kmh
            MapFeeder.shared.onLocation(lat: car.latitude, lng: car.longitude,
                                        bearing: Double(l.heading), kmh: kmh)
        }
        // 路线权威来源只有 startNavi 与 onNaviInfo 的新 rk 分支：
        // 这里不再按旧 activeRouteKey 重发，否则会把偏航重算后的新路线覆盖回旧路线。
    }

    /// NavBase 圆屏协议：方向串 "<dir>,<米>" 驱动大箭头页和橙环；
    /// "#e,剩余米,HHMM,红绿灯数" 驱动地图页 HUD 的剩余里程 / 到达时间。
    private func pushGuidance(dist: Int) {
        let d = dist >= 1000 ? (dist + 50) / 100 * 100 : dist
        let wireDir = lastDir == "A" ? "S" : lastDir
        let msg = "\(wireDir),\(d)"
        if msg != lastGuidance { lastGuidance = msg; ble.send(msg) }

        let rm = naviRemainMeters >= 0 ? naviRemainMeters : (routeOptions.first?.meters ?? 0)
        let roundedRm = rm >= 1000 ? (rm + 50) / 100 * 100 : rm
        let eta = Calendar.current.date(byAdding: .second,
                                        value: max(0, naviRemainSeconds), to: Date()) ?? Date()
        let hh = Calendar.current.component(.hour, from: eta)
        let mm = Calendar.current.component(.minute, from: eta)
        let trip = "#e,\(roundedRm),\(hh * 100 + mm),\(max(0, naviRemainLights))"
        if trip != lastTrip { lastTrip = trip; ble.send(trip) }

        // 'B' 文字位图：大箭头页的 slot 0 路名 / slot 1 底部信息（地图页 HUD 用 #e，不受影响）
        let road = lastInstruction.isEmpty ? clean(destinationName) : clean(lastInstruction)
        if road != lastRoadText {
            lastRoadText = road
            TextImage.send(slot: 0, road, maxW: 290, size: 26, minSize: 18)
        }
        let km = rm >= 1000 ? String(format: "%.1fkm", Double(rm) / 1000) : "\(rm)m"
        var bottom = String(format: "%@ · %02d:%02d到达", km, hh, mm)
        if naviRemainLights > 0 { bottom += " · \(naviRemainLights)个红绿灯" }
        if bottom != lastBottomText {
            lastBottomText = bottom
            TextImage.send(slot: 1, bottom, maxW: 240, size: 19, minSize: 15)
        }
    }

    // MARK: - 圆屏导航提示条 / 路况（对应固件 #y / #u / #x / #h）
    /// 重新规划中：偏航/拥堵重算时亮提示条；算路成功后收起。
    fileprivate func sendRerouteStart() {
        guard navigating, !finishing else { return }
        ble.send("#y,1")
    }
    fileprivate func sendRerouteEnd() {
        ble.send("#y,0")
    }
    /// 前方路况光柱：高德返回按路段顺序的 [AMapNaviTrafficStatus]，
    /// 每段有 length（米）和 status（0未知/1通畅/2缓行/3阻塞/4严重阻塞）。
    /// 固件需要「离起点的累计米数」的三元组 (起,止,状态)，这里累加 length 换算，
    /// 只发缓行以上（>=2）的段，合并相邻同状态段，最多 10 组（固件 TRAF_MAX=40）。
    fileprivate func sendTraffic(_ list: [AMapNaviTrafficStatus]?) {
        guard navigating, !finishing else { return }
        guard let list = list, !list.isEmpty else { ble.send("#u"); return }
        var cursor = 0                       // 距路线起点累计米数
        var groups: [(a: Int, b: Int, s: Int)] = []
        for item in list {
            let len = max(0, Int(item.length))
            let raw = Int(item.status.rawValue)
            // 高德新版 dkgreen 表达（100~400）归一到 0~4；老枚举 0~4 原样使用
            let st: Int
            if raw >= 400 { st = 4 }
            else if raw >= 300 { st = 3 }
            else if raw >= 200 { st = 2 }
            else if raw >= 100 { st = 1 }
            else { st = raw }
            let a = cursor, b = cursor + len
            cursor = b
            if st < 2 { continue }            // 未知/通畅不画
            if let last = groups.indices.last, groups[last].s == st, groups[last].b == a {
                groups[last].b = b            // 相邻同状态合并
            } else if groups.count < 10 {
                groups.append((a, b, st))
            }
        }
        if groups.isEmpty { ble.send("#u"); return }
        let fields = groups.map { "\($0.a),\($0.b),\($0.s)" }.joined(separator: ",")
        ble.send("#u," + fields)
    }
    /// GPS 信号弱：高德强度等级 <=1 视为弱（0 无信号 / 1 弱 / 2 中 / 3 强 / 4 很强）
    fileprivate func sendGpsWeak(_ strength: Int) {
        let weak = strength <= 1
        if weak != lastGpsWeak { lastGpsWeak = weak; ble.send("#x,\(weak ? 1 : 0)") }
    }
    /// 更快路线建议：不同高德版本 info 字段名不一，统一发 "#h"（固件显示 "FASTER ROUTE"，不依赖具体属性）
    fileprivate func sendFasterRoute(_ info: AMapNaviSuggestChangeMainNaviRouteInfo?) {
        _ = info   // 保留参数以匹配回调签名，不读取不确定字段，保证跨 SDK 版本编译稳定
        ble.send("#h")
    }

    // MARK: - 工具
    private func clean(_ s: String) -> String {
        s.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "\n", with: " ")
    }
    static func iconToDir(_ icon: Int) -> String {
        switch icon {
        case 2, 6, 21: return "L"
        case 3, 7, 22: return "R"
        case 4, 65: return "SL"
        case 5, 66: return "SR"
        case 8, 19, 24: return "U"
        case 15: return "A"
        default: return "S"
        }
    }
    static func turnCode(_ dir: String) -> Int {
        switch dir {
        case "S": return 0
        case "L", "SL": return 1
        case "R", "SR": return 2
        case "U": return 3
        case "A": return 4
        default: return 0
        }
    }
    static func distM(_ lat1: Double, _ lng1: Double, _ lat2: Double, _ lng2: Double) -> Double {
        let k = Double.pi / 180
        let x = (lng2 - lng1) * k * cos((lat1 + lat2) / 2 * k)
        let y = (lat2 - lat1) * k
        return (x * x + y * y).squareRoot() * 6_371_000.0
    }
    static func offset(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> (Double, Double) {
        let lat0 = a.latitude * .pi / 180
        let north = (b.latitude - a.latitude) * 111320.0
        let east = (b.longitude - a.longitude) * 111320.0 * cos(lat0)
        return (east, north)
    }
    /// WGS84 → GCJ-02（高德坐标）
    static func wgsToGcj(_ lat: Double, _ lng: Double) -> (lat: Double, lng: Double) {
        let a = 6378245.0, ee = 0.00669342162296594323
        func dLat(_ x: Double, _ y: Double) -> Double {
            var r = -100 + 2*x + 3*y + 0.2*y*y + 0.1*x*y + 0.2*sqrt(abs(x))
            r += (20*sin(6*x*Double.pi) + 20*sin(2*x*Double.pi)) * 2/3
            r += (20*sin(y*Double.pi) + 40*sin(y/3*Double.pi)) * 2/3
            r += (160*sin(y/12*Double.pi) + 320*sin(y*Double.pi/30)) * 2/3
            return r
        }
        func dLng(_ x: Double, _ y: Double) -> Double {
            var r = 300 + x + 2*y + 0.1*x*x + 0.1*x*y + 0.1*sqrt(abs(x))
            r += (20*sin(6*x*Double.pi) + 20*sin(2*x*Double.pi)) * 2/3
            r += (20*sin(x*Double.pi) + 40*sin(x/3*Double.pi)) * 2/3
            r += (150*sin(x/12*Double.pi) + 300*sin(x/30*Double.pi)) * 2/3
            return r
        }
        let la = dLat(lng - 105, lat - 35), lo = dLng(lng - 105, lat - 35)
        let rad = lat / 180 * Double.pi
        var magic = sin(rad); magic = 1 - ee * magic * magic
        let sq = sqrt(magic)
        let nlat = la * 180 / ((a * (1 - ee)) / (magic * sq) * Double.pi)
        let nlng = lo * 180 / (a / sq * cos(rad) * Double.pi)
        return (lat + nlat, lng + nlng)
    }
}

// MARK: - 高德搜索回调（运行时登记协议，避免 Swift 方法名冲突）
private final class SearchCallbacks: NSObject {
    weak var owner: RoutePlanner?
    override init() {
        super.init()
        class_addProtocol(SearchCallbacks.self, AMapSearchDelegate.self)
    }
    @objc(onInputTipsSearchDone:response:)
    func tipsDone(_ req: AMapInputTipsSearchRequest?, _ resp: AMapInputTipsSearchResponse?) {
        owner?.tipsDone(req, resp)
    }
    @objc(AMapSearchRequest:didFailWithError:)
    func fail(_ req: Any?, error: NSError?) { owner?.searchFail(req, error) }
}

// MARK: - 高德导航回调（运行时登记协议）
private final class NaviCallbacks: NSObject {
    weak var owner: RoutePlanner?
    /// 由 RoutePlanner.startNavi 在每次启动导航时同步写入
    var generation = 0
    override init() {
        super.init()
        class_addProtocol(NaviCallbacks.self, AMapNaviDriveManagerDelegate.self)
        // 关键：诱导信息/位姿/路况等更新回调属于 AMapNaviDriveDataRepresentable，
        // 不在 AMapNaviDriveManagerDelegate 里。只注册 delegate 会导致 onNaviInfo/
        // onNaviLocation/traffic 永不触发（车标不动、HUD 不更新、看门狗误杀）。
        // 这里同时登记 dataRepresentable 协议，再由 attachNavi 用 addDataRepresentative 注册。
        class_addProtocol(NaviCallbacks.self, AMapNaviDriveDataRepresentable.self)
    }
    var asDataRepresentative: AMapNaviDriveDataRepresentable? {
        (self as AnyObject) as? AMapNaviDriveDataRepresentable
    }
    private func onMain(_ body: @escaping (RoutePlanner) -> Void) {
        let action = { [weak owner = owner] in guard let o = owner else { return }; body(o) }
        if Thread.isMainThread { action() } else { DispatchQueue.main.async(execute: action) }
    }
    /// 同 MotoNav NaviSessionCallbacks：回调到达时在回调线程捕获会话代次，
    /// 切到主线程后再由 RoutePlanner.accepts 过滤，旧 delegate 的迟到回调不会污染新一程。
    private func onSession(_ guidance: Bool, _ body: @escaping (RoutePlanner) -> Void) {
        let g = generation
        let p = owner?.planGeneration ?? 0
        let action = { [weak owner = owner] in
            guard let o = owner, o.accepts(g, plan: p, guidance: guidance) else { return }
            body(o)
        }
        if Thread.isMainThread { action() } else { DispatchQueue.main.async(execute: action) }
    }
    @objc(driveManagerOnCalculateRouteSuccess:)
    func routeOkOld(_ m: AMapNaviDriveManager) { onSession(false) { $0.routeDone() } }
    @objc(driveManager:onCalculateRouteSuccessWithType:)
    func routeOkNew(_ m: AMapNaviDriveManager, type: Int) { onSession(false) { $0.routeDone() } }
    @objc(driveManager:onCalculateRouteFailure:)
    func routeFail(_ m: AMapNaviDriveManager, error: NSError?) { onSession(false) { $0.routeFail(error) } }
    @objc(driveManager:updateNaviInfo:)
    func naviInfo(_ m: AMapNaviDriveManager, info: AMapNaviInfo?) { onSession(true) { $0.onNaviInfo(info) } }
    @objc(driveManager:updateNaviLocation:)
    func naviLoc(_ m: AMapNaviDriveManager, location: AMapNaviLocation?) { onSession(true) { $0.onNaviLocation(location) } }
    @objc(driveManagerDidEndEmulatorNavi:)
    func emuEnd(_ m: AMapNaviDriveManager) {
        let g = generation                 // 在回调线程捕获，落主队列时再比对当前 generation
        onMain { $0.finishFromCallback("模拟导航到达终点", gen: g) }
    }
    @objc(driveManagerOnArrivedDestination:)
    func arrived(_ m: AMapNaviDriveManager) {
        let g = generation
        onMain { $0.finishFromCallback("已到达目的地", gen: g) }
    }
    @objc(driveManager:playNaviSoundString:soundStringType:)
    func sound(_ m: AMapNaviDriveManager, text: String?, type: Int) {
        onMain { $0.speak(text) }
    }
    @objc(driveManagerIsNaviSoundPlaying:)
    func soundPlaying(_ m: AMapNaviDriveManager) -> Bool {
        guard Thread.isMainThread else { return false }
        return owner?.speechSpeaking ?? false
    }
    @objc(driveManagerNeedRecalculateRouteForYaw:)
    func yaw(_ m: AMapNaviDriveManager) { onSession(true) { $0.status = "偏航，正在重新规划…"; $0.sendRerouteStart() } }
    @objc(driveManagerNeedRecalculateRouteForTrafficJam:)
    func jam(_ m: AMapNaviDriveManager) { onSession(true) { $0.status = "前方拥堵，正在重新规划…"; $0.sendRerouteStart() } }

    // 以下回调高德在导航中会主动调用，补齐空实现避免 unrecognized selector 崩溃
    @objc(driveManager:updateGPSSignalStrength:)
    func gps(_ m: AMapNaviDriveManager, strength: Int) { onSession(true) { $0.sendGpsWeak(strength) } }
    @objc(driveManager:onSuggestChangeMainNaviRoute:)
    func suggest(_ m: AMapNaviDriveManager, info s: AMapNaviSuggestChangeMainNaviRouteInfo?) {
        onSession(true) { $0.sendFasterRoute(s) }
    }
    @objc(driveManager:updateCameraInfos:)
    func cameras(_ m: AMapNaviDriveManager, cams: [AMapNaviCameraInfo]?) {
        onSession(true) { $0.updateCameras(cams ?? []) }
    }
    @objc(driveManager:updateTrafficFacilities:)
    func facilities(_ m: AMapNaviDriveManager, list: [AMapNaviTrafficFacilityInfo]?) {}
    @objc(driveManager:updateTrafficStatus:)
    func traffic(_ m: AMapNaviDriveManager, status: [AMapNaviTrafficStatus]?) {
        onSession(true) { $0.sendTraffic(status) }
    }
    @objc(driveManager:showLaneBackInfo:laneSelectInfo:)
    func laneShow(_ m: AMapNaviDriveManager, back: String?, select: String?) {
        onSession(true) { $0.onLanes(back: back ?? "", select: select ?? "") }
    }
    @objc(driveManagerHideLaneInfo:)
    func laneHide(_ m: AMapNaviDriveManager) { onSession(true) { $0.clearLaneOverlay() } }
    @objc(driveManager:showCrossImage:)
    func crossShow(_ m: AMapNaviDriveManager, image: UIImage?) {
        guard let image = image else { return }
        onSession(true) { $0.naviCrossImage = image }
    }
    @objc(driveManagerHideCrossImage:)
    func crossHide(_ m: AMapNaviDriveManager) { onSession(true) { $0.naviCrossImage = nil } }
    @objc(driveManager:updateCruiseElecCameraInfos:)
    func cruiseCams(_ m: AMapNaviDriveManager, list: [AMapNaviTrafficFacilityInfo]?) {}
    @objc(driveManager:updateCruiseInfo:)
    func cruiseInfo(_ m: AMapNaviDriveManager, info c: AMapNaviCruiseInfo?) {}
}
