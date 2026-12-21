import Foundation
import UIKit
import CoreLocation

// ============================================================================
// 光栅底图 / 真实路线推送（与 MotoNav 完全同一条数据链路）
//
//   高德 MAMapView 离屏截图 → 地理标定重采样 1200×1200（2 米/像素）
//   → MapGeo.classifyAmapBase 生成 4bit 材质索引 → MapGeo.encodeRaster 行 RLE
//   → BLE 'M' type=3 bulk → 固件 RasterDecoder/RasterRenderer 画罪恶都市光栅地图
//   路线：MapGeo.encodeRoute 米制差分点 → 'M' type=2 → 固件 RouteRenderer 贴路网画洋红折线
//   位姿：#p,frameId,x分米,y分米,hdg,kmh —— frameId 必须与光栅/路线包头一致
//
// 已彻底移除旧的 224×224 语义网格（M type=1）：那是用户明确否决的色块地图。
// ============================================================================
final class MapFeeder: ObservableObject {
    static let shared = MapFeeder()

    static let TYPE_ROUTE = 2
    static let TYPE_RASTER = 3

    private let HALF = 1200.0              // 光栅块半边长（米），整块 2400×2400 m
    private let REFRESH = 650.0            // 离块中心超过这个距离就准备下一块（基准）
    private let AHEAD = 450.0              // 新块中心往前偏移
    private let RESEND = 8.0               // 路线未确认时重发间隔
    // v1.0.36：20 秒太长 —— 120km/h 下 20 秒能跑 667m，足以冲出新块覆盖范围；
    // 回执丢失或 stagedUpgrade 暂存时要尽快放行，否则导航中途底图一直出不来。
    private let CONFIRM_TIMEOUT = 6.0      // 光栅 K 回执最长等待
    private let worker = DispatchQueue(label: "motopeek.raster", qos: .userInitiated)

    @Published private(set) var status = "光栅底图：导航/巡航时自动准备"
    @Published private(set) var detail = ""

    private(set) var frame: MapGeo.Frame?
    private var pose: (x: Double, y: Double, bearing: Double, kmh: Int)?
    private var lastBearing: Double?

    // 当前光栅块
    private var chunkId = 0
    private var chunkBytes: Data?
    private var chunkCx = 0.0, chunkCy = 0.0
    private var haveChunk = false
    private var chunkAcked = false
    private var chunkSentAt = Date.distantPast
    private var awaitingConfirm = false
    private var stagedUpgrade: Data?        // 建筑包：等道路包 K 回执后再发，避免整批替换丢片
    private var chunkStyle = 1
    private var fetching = false
    private var requestSerial = 0
    private var workToken = PeekCancelToken()
    private var lastFetchFail = Date.distantPast
    // v1.0.32 回退 v1.0.30 的 setRenderingAvailable 截图暂停：
    // 首块底图（含建筑）实际要 5~15 秒才截完，导航页 3.5 秒强制 cancel 会把
    // 唯一一块底图掐掉，之后 canCapture=false 让它永远不再截 —— 圆屏因此一直
    // 停在 HUD 大字页。真正的卡顿根因是折线点稀疏（已用 MotorRoute.at 插值修掉），
    // 截图只需进入导航时一次，不会持续卡。这里恢复底图能正常截取与推送。

    // 当前路线
    private var routeId = 0
    private var routeKey = ""
    private var routeBytes: Data?
    private var routeAcked = false
    private var routeSentAt = Date.distantPast

    private var hostAttached = false
    private let ble = BleLink.shared
    private let router = RoutePlanner.shared

    private init() {
        ScreenSettings.shared.onStyleChange = { [weak self] in
            self?.onStyleChanged()
        }
    }

    // MARK: - 位姿（NavBase 的 "#p,坐标系,x分米,y分米,朝向,车速"）

    /// 高德 GCJ-02 坐标。由系统定位或 AMapNaviLocation 调用，约 1Hz。
    func onLocation(lat: Double, lng: Double, bearing: Double, kmh: Int) {
        let f = ensureFrame(lat: lat, lng: lng)
        let x = f.x(lng), y = f.y(lat)
        pose = (x, y, bearing, kmh)
        var hdg = bearing
        if kmh >= 4 || lastBearing == nil {
            if kmh >= 4 { lastBearing = bearing }
        } else { hdg = lastBearing ?? bearing }
        ble.send("#p,\(f.id),\(Int((x * 10).rounded())),\(Int((y * 10).rounded())),\(Int(hdg.rounded())),\(kmh)")
        // 同 MotoNav：位姿只走 BLE #p，不再每帧写 @Published mapCenter（无人订阅，
        // 却会让整个导航页 SwiftUI body 每 0.25s 重算一次，是手机端掉帧的来源之一）。
        checkCoverage(f, bearing: bearing, kmh: kmh)
        checkResend()
    }

    /// 兼容旧调用点：系统定位给的是 WGS84，转成 GCJ-02 再走光栅坐标系。
    func onLocation(_ coord: CLLocationCoordinate2D) {
        let g = RoutePlanner.wgsToGcj(coord.latitude, coord.longitude)
        onLocation(lat: g.lat, lng: g.lng, bearing: 0, kmh: 0)
    }

    /// 高德 GCJ-02 坐标 → 小地图平面坐标（米）；同 MotoNav，供电子眼叠加层使用
    func toFrame(_ lat: Double, _ lng: Double) -> (x: Int, y: Int)? {
        guard let f = frame else { return nil }
        return (Int(f.x(lng).rounded()), Int(f.y(lat).rounded()))
    }

    /// 开始导航 / 巡航时立刻准备底图
    func start() {
        guard let f = frame, let p = pose else { return }
        haveChunk = false
        awaitingConfirm = false
        stagedUpgrade = nil
        // v1.0.28：导航中不再换块，进导航这一块要把中心往前放，尽量覆盖前方行程。
        // 用最近一次航向把中心前移 AHEAD；底图半边长 1200m，够覆盖一段市内路线。
        var bx = p.x, by = p.y
        if router.navigating {
            let a = (lastBearing ?? 0) * .pi / 180
            bx = p.x + sin(a) * AHEAD
            by = p.y + cos(a) * AHEAD
        }
        if ScreenSettings.shared.navTheme != 11 { fetchChunk(f, cx: bx, cy: by) }
        if let bytes = routeBytes { ble.sendBulk(type: Self.TYPE_ROUTE, id: routeId, data: bytes) }
    }

    /// v1.0.32：不再因导航页显示而暂停截图（那会把唯一一块底图掐掉，圆屏永远出不来）。
    /// 只需保证切回前台/重连时允许补截即可。
    func setRenderingAvailable(_ active: Bool) {
        if active { lastFetchFail = .distantPast }
    }

    /// 退出导航
    func stop() {
        workToken.cancel()
        requestSerial += 1
        fetching = false
        stagedUpgrade = nil
        awaitingConfirm = false
        chunkAcked = false
    }

    private func ensureFrame(lat: Double, lng: Double) -> MapGeo.Frame {
        if let f = frame { return f }
        let la = (lat * 10).rounded() / 10, lo = (lng * 10).rounded() / 10
        let id = ((Int((la * 10).rounded()) * 7919 + Int((lo * 10).rounded()) * 104729) & 0x7FFF) | 1
        let f = MapGeo.Frame(refLat: la, refLng: lo, id: id)
        frame = f
        return f
    }

    /// 用已知的 GCJ-02 坐标（算路结果的起点）立即建立 frame/pose，不依赖系统 GPS。
    /// 导航启动时预热，避免 onRoute()/start() 因 frame 为 nil 静默丢包。
    func primeFrame(lat: Double, lng: Double, bearing: Double = 0, kmh: Int = 0) {
        let f = ensureFrame(lat: lat, lng: lng)
        let x = f.x(lng), y = f.y(lat)
        pose = (x, y, bearing, kmh)
        ble.send("#p,\(f.id),\(Int((x * 10).rounded())),\(Int((y * 10).rounded())),\(Int(bearing.rounded())),\(kmh)")
    }

    // MARK: - 底图准备

    private func checkCoverage(_ f: MapGeo.Frame, bearing: Double, kmh: Int) {
        // NavBase 主题 11（龙珠雷达）自带雷达扫描线，不需要光栅底图
        guard ScreenSettings.shared.navTheme != 11 else { return }
        guard ble.connected, router.keyReady, router.navigating || router.cruising,
              let p = pose else { return }
        if awaitingConfirm, Date().timeIntervalSince(chunkSentAt) > CONFIRM_TIMEOUT {
            awaitingConfirm = false       // 回执丢失：放行重发，不把链路永久卡死
        }
        let distance = hypot(p.x - chunkCx, p.y - chunkCy)
        // v1.0.34 恢复按距离换块：v1.0.28 曾为「止卡顿」把导航中的换块冻结，
        // 但只留 start() 那一块 2400×2400m 光栅，跑出去之后固件 rasOK=false，
        // 导航页退化成 fillScreen(C_BLOCK) 白底 + 矢量蓝色折线 —— 用户反馈的
        // 「模拟导航到后面只有蓝色折线、底图一片白色」。真正的卡顿根因是折线点
        // 稀疏（已用 MotorRoute.at 插值修掉），与换块无关，因此恢复 MotoNav 的
        // 覆盖策略：离块中心超过 REFRESH 就准备下一块，并保留 bulkPending 门控防叠加。
        // v1.0.36：块中心前方只有 HALF+AHEAD=1650m，截图(5~15s)+BLE 整块传输+
        // 固件分片解码合计可能十几秒；120km/h 下固定 650m 只剩约 30 秒余量，
        // 常常还没换好就跑出覆盖。按车速提前换块，高速时把触发距离压到 350m。
        let lead = min(300.0, max(0, Double(kmh)) * 2.5)
        let refresh = max(350.0, REFRESH - lead)
        // v1.0.38：把「截图」与「整包发送/解码」解耦。旧实现必须等上一块 K 回执
        // （awaitingConfirm）结束才允许截下一块，截图 5~15s + 分片解码数秒串行叠加，
        // 车标跑出旧块覆盖后固件就 fillScreen(C_BLOCK) 白底，直到新块解码完才
        // 「闪一下」换上 —— 正是用户反馈的衔接卡顿与纯白底图。
        // 现在在上一块仍在传输/解码时就按更早阈值预截下一块，结果暂存 stagedUpgrade，
        // K 回执一到达立即推送，衔接不再有白底空窗。stagedUpgrade==nil 防止重复预截。
        let prefetch = max(220.0, refresh * 0.55)
        let distanceRefresh = distance > prefetch
        let needsMap = !haveChunk || distanceRefresh || chunkStyle != ScreenSettings.shared.navTheme
        // 同 MotoNav：上一批 bulk 还没发完就不再排下一批，避免截图/重发包叠加把主线程与链路压死。
        // v1.0.36 失败冷却 6s → 2s：截图被抢占/取消后要尽快重试，否则中途底图空白拉得很长。
        guard needsMap, !fetching, stagedUpgrade == nil, !ble.bulkPending,
              Date().timeIntervalSince(lastFetchFail) > 2,
              UIApplication.shared.applicationState == .active else { return }
        let a = bearing * .pi / 180
        let ahead = kmh > 5 ? AHEAD : 0
        fetchChunk(f, cx: p.x + sin(a) * ahead, cy: p.y + cos(a) * ahead)
    }

    private func fetchChunk(_ f: MapGeo.Frame, cx: Double, cy: Double) {
        ensureCaptureHost()
        fetching = true
        requestSerial += 1
        let serial = requestSerial
        let token = PeekCancelToken()
        workToken.cancel()
        workToken = token
        let style = ScreenSettings.shared.navTheme
        // v1.0.38：建筑不再因车速被跳过。旧逻辑高速（>=15km/h）时除原版外
        // 一律 includeBuildings=false，于是同一段导航里有的块带 4..7 屋顶类别、
        // 有的块只有路网，圆屏建筑「有时候有有时候没有」，切换瞬间配色与立体
        // 效果还会整屏跳变（用户看到的闪一下）。现在每块都走同一条
        // 道路+建筑一次成包链路，配合预截让建筑提取与上一块解码并行；
        // shouldYield 仍能在新块请求到来时让出主线程，不会霸占渲染。
        let buildings = AmapCapturePolicy.supportsBuildings(style)
        status = "光栅底图：正在准备 1200×1200（2 米/像素）"
        let view = pose.map { BuildingView(x: $0.x, y: $0.y, bearing: lastBearing, radius: 1200) }
        worker.async { [weak self] in
            guard let self = self else { return }
            do {
                // 道路 + 建筑一次成包后再推给圆屏：不再 onBaseReady 先发道路包，
                // 否则圆屏会先显示纯道路底图，过几秒建筑才"啪"地补上来。
                // 等 build 返回完整包（本身已含道路与建筑）一次性下发，两边一起出现。
                let result = try AmapSdkRaster.build(
                    f, cx: cx, cy: cy,
                    includeBuildings: buildings,
                    shouldCancel: { token.isCancelled },
                    style: style,
                    buildingView: view,
                    shouldYield: { token.isCancelled })
                DispatchQueue.main.async {
                    guard self.requestSerial == serial else { return }
                    self.fetching = false
                    self.acceptChunk(result.bytes, style: style)   // 道路+建筑完整包，一次推送
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.requestSerial == serial else { return }
                    self.fetching = false
                    self.lastFetchFail = Date()
                    self.status = "光栅底图准备失败：\(error.localizedDescription)，稍后重试"
                }
            }
        }
    }

    /// 一份光栅包接收入队。同一时刻只允许一份 bulk 在空中，否则固件组装状态会被新 id 重置。
    private func acceptChunk(_ bytes: Data, style: Int) {
        guard ble.connected, RasterPacket.valid(bytes), MapStyleTransfer.matches(bytes, style: style) else { return }
        if awaitingConfirm { stagedUpgrade = bytes; return }
        let b = [UInt8](bytes)
        chunkCx = Double(RasterPacket.i32(b, 2)) + HALF
        chunkCy = Double(RasterPacket.i32(b, 6)) - HALF
        chunkBytes = bytes
        chunkStyle = style
        haveChunk = true
        chunkId = (chunkId + 1) & 0xFF
        chunkAcked = false
        awaitingConfirm = true
        chunkSentAt = Date()
        detail = "光栅 #\(chunkId)：\(bytes.count / 1024) KB\(RasterPacket.isBuilding(bytes) ? "（含建筑）" : "")"
        status = "光栅底图：已推送，等待圆屏确认"
        ble.sendBulk(type: Self.TYPE_RASTER, id: chunkId, data: bytes)
    }

    /// 圆屏回 "K,type,id"（解码完成）/ "N,type,id"（解码失败要求整包重发）
    func onAck(type: Int, id: Int, ok: Bool) {
        if type == Self.TYPE_RASTER {
            guard id == chunkId else { return }
            if !ok {
                awaitingConfirm = false; chunkAcked = false; chunkBytes = nil; haveChunk = false
                stagedUpgrade = nil
                RouteMapCache.shared.clear()
                status = "光栅底图：圆屏解码失败，重新准备"
                return
            }
            awaitingConfirm = false
            chunkAcked = true
            status = "光栅底图：圆屏已确认（罪恶都市光栅生效）"
            if let up = stagedUpgrade, up != chunkBytes {
                stagedUpgrade = nil
                acceptChunk(up, style: chunkStyle)
            } else { stagedUpgrade = nil }
        } else if type == Self.TYPE_ROUTE && id == routeId {
            routeAcked = ok
        }
    }

    /// 旧版本回执入口（BleLink 已改走 onAck，这里保留以免外部误调用）
    func confirmReceived() { awaitingConfirm = false; chunkAcked = true }

    /// 蓝牙重连：圆屏可能重启过，光栅和路线全部重发
    func resendAll() {
        chunkAcked = false
        awaitingConfirm = false
        routeAcked = false
        if let b = chunkBytes { acceptChunk(b, style: chunkStyle) }
        if let r = routeBytes { ble.sendBulk(type: Self.TYPE_ROUTE, id: routeId, data: r); routeSentAt = Date() }
    }

    private func checkResend() {
        guard ble.connected else { return }
        // 同 MotoNav：只要还有大块分片在排队/在途，就绝不重发。
        // 之前圆屏没及时回 K 时，这里每 2 秒把整块光栅（几百个 ATT 分片）重新塞进
        // 队列，链路一直被 bulk 霸占，#p 位姿被反复挤后 —— 手机和圆屏的车标就
        // "隔几秒往前挪一下"。这是两端同时卡顿的根因，v1.0.30 按 MotoNav 回退修复。
        guard !ble.bulkPending else { return }
        if awaitingConfirm, Date().timeIntervalSince(chunkSentAt) > CONFIRM_TIMEOUT {
            awaitingConfirm = false
        }
        if !awaitingConfirm, !chunkAcked, Date().timeIntervalSince(chunkSentAt) > 2 {
            if let up = stagedUpgrade {
                stagedUpgrade = nil
                acceptChunk(up, style: chunkStyle)
            } else if let b = chunkBytes {
                awaitingConfirm = true
                chunkSentAt = Date()
                ble.sendBulk(type: Self.TYPE_RASTER, id: chunkId, data: b)
            }
        }
        if let r = routeBytes, !routeAcked, Date().timeIntervalSince(routeSentAt) > RESEND {
            ble.sendBulk(type: Self.TYPE_ROUTE, id: routeId, data: r)
            routeSentAt = Date()
        }
    }

    // MARK: - 真实路线（'M' type=2，贴着路网走的洋红折线）

    /// 高德 GCJ-02 折线；路线变了（新规划 / 偏航重算）就重新打包。
    func onRoute(key: String, coords: [CLLocationCoordinate2D]) -> Bool {
        guard coords.count >= 2 else { return false }
        // 自举：室内无 GPS、frame 还没建立时，用路线首点建 frame，
        // 否则整条路线会被静默丢弃（这是"圆屏无路径"的根因）。
        let f = frame ?? ensureFrame(lat: coords[0].latitude, lng: coords[0].longitude)
        if key == routeKey { return true }
        var pts = [Double](repeating: 0, count: coords.count * 2)
        for (i, c) in coords.enumerated() {
            pts[2 * i] = f.x(c.longitude)
            pts[2 * i + 1] = f.y(c.latitude)
        }
        let bytes = MapGeo.encodeRoute(frameId: f.id, pts: pts, maxPts: 20000)
        guard bytes.count > 12, bytes.count <= 96 * 1024 else { return false }
        routeKey = key
        routeId = (routeId + 1) & 0xFF
        routeBytes = bytes
        routeAcked = false
        routeSentAt = Date()
        ble.sendBulk(type: Self.TYPE_ROUTE, id: routeId, data: bytes)
        detail = "路线 #\(routeId)：\(coords.count) 点 / \(bytes.count / 1024) KB"
        return true
    }

    func clearRoute() {
        routeKey = ""
        routeBytes = nil
        routeAcked = false
    }

    // MARK: - 风格 / 截图宿主

    private func onStyleChanged() {
        let style = ScreenSettings.shared.navTheme
        RouteMapCache.shared.clear()
        chunkStyle = style
        haveChunk = false
        chunkAcked = false
        awaitingConfirm = false
        stagedUpgrade = nil
        workToken.cancel(); requestSerial += 1; fetching = false
        if style != 11, let f = frame, let p = pose, router.navigating || router.cruising {
            fetchChunk(f, cx: p.x, cy: p.y)
        }
    }

    /// AmapCaptureHost 需要一个在 window 层级里的 UIView 才会真正拉瓦片。
    /// 用 1×1、alpha 0.01、不吃触摸的容器挂在 keyWindow 上（与 Nav 的 SwiftUI Surface 等价）。
    private func ensureCaptureHost() {
        guard !hostAttached else { return }
        let v = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        v.alpha = 0.01
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        let win = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        guard let win = win else { return }
        win.addSubview(v)
        AmapCaptureHost.shared.attach(v)
        hostAttached = true
    }
}

/// 后台任务取消令牌（替代 Nav 的 MapWorkToken）
private final class PeekCancelToken {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}
