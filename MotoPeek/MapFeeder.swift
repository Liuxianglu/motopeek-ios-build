import Foundation
import UIKit
import CoreLocation
import ObjectiveC

// ============================================================================
// 真实地图底图推送（MotoNav 同款思路，我们自己的精简实现）
//   iOS 用高德 MAMapView 截取「当前位置真实地图」→ 下采样成语义网格（道路/水域/绿地/建筑）
//   → 经 BLE 'M' bulk 分包推到圆屏 → 固件按 4 种风格调色板渲染，车固定在中心、车头朝上。
//   这样巡航/导航显示的都是真实当前位置与真实路网，不再是固件里写死的虚拟格子。
//   固件风格设置改变时，App 会重新截图并以新风格语义重新推送。
// ============================================================================
final class MapFeeder: NSObject, ObservableObject {
    static let shared = MapFeeder()

    // 网格规格：224×224，每格 5 米 → 覆盖约 1.12 公里见方（视野不变，色块尺寸减半）
    // 固件 v1.4.19 的 RMAP_MAX_N 已放宽到 256；两端必须配套。
    private let N = 224
    private let metersPerCell: Float = 5.0
    private let shotSize: CGFloat = 560
    private let TYPE_MAP = 1
    private var mapId: UInt8 = 0

    @Published var status = "底图：导航/巡航时自动下载真实地图"
    @Published var lastSendAt = Date.distantPast
    private var lastCenter: CLLocationCoordinate2D?
    private var lastStyle = -1
    private var fetching = false
    /// 上一批地图已排队但圆屏还没回 K,1,id 确认。
    /// 期间禁止再截图：sendMapBulk 会整批替换队列，固件组装状态被新 id 重置就永远收不齐。
    private var awaitingConfirm = false
    private let worker = DispatchQueue(label: "motopeek.map", qos: .userInitiated)
    private var offscreen: MAMapView?
    private var container: UIView?
    private var captureSerial = 0

    private let ble = BleLink.shared
    private let router = RoutePlanner.shared

    private override init() {
        super.init()
        // 风格变化时重新截图推送
        ScreenSettings.shared.onStyleChange = { [weak self] in
            self?.lastStyle = -1
            if let c = self?.lastCenter { self?.capture(center: c, force: true) }
        }
    }

    /// 定位更新时调用：位置变化超过阈值、或风格变化，就重新截图
    func onLocation(_ coord: CLLocationCoordinate2D) {
        router.mapCenter = coord
        guard router.keyReady else { return }
        if let last = lastCenter,
           RoutePlanner.distM(coord.latitude, coord.longitude, last.latitude, last.longitude) < 350,
           ScreenSettings.shared.style == lastStyle { return }
        capture(center: coord, force: false)
    }

    /// 开始巡航/导航时立即抓一张
    func start() {
        guard let c = router.mapCenter ?? CLLocationManager().location?.coordinate else { return }
        lastCenter = nil
        capture(center: c, force: true)
    }

    /// 固件收齐 'M' 包后回 "K,1,id"；收到即表示真实地图已在圆屏生效
    func confirmReceived() {
        awaitingConfirm = false
        status = "底图：圆屏已确认接收（真实地图生效）"
    }

    private func capture(center: CLLocationCoordinate2D, force: Bool) {
        guard !fetching, router.keyReady else { return }
        // 上一批还在等圆屏确认时不要重截，避免整批替换导致固件永远组装不完整。
        // 45 秒兜底：回执丢失/断链后放行重发，不把状态永久卡死。
        if awaitingConfirm {
            if Date().timeIntervalSince(lastSendAt) < 45 { return }
            awaitingConfirm = false
        }
        fetching = true
        lastCenter = center
        lastStyle = ScreenSettings.shared.style
        captureSerial += 1
        let serial = captureSerial
        let gcj = RoutePlanner.wgsToGcj(center.latitude, center.longitude)
        worker.async { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.buildOffscreenIfNeeded()   // MAMapView/UIView 必须在主线程创建
                guard serial == self.captureSerial, let m = self.offscreen else { self.fetching = false; return }
                m.setCenter(CLLocationCoordinate2D(latitude: gcj.lat, longitude: gcj.lng), animated: false)
                m.zoomLevel = self.zoomForMeters(Double(self.N) * Double(self.metersPerCell), lat: gcj.lat, size: self.shotSize)
                // 等瓦片渲染，再截图
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    m.takeSnapshot(in: m.bounds, timeoutInterval: 3) { img, state in
                        self.fetching = false
                        // 高德 SDK 各版本 state 语义不一，拿到图片就继续，不因 state != 0 丢弃
                        guard let img = img else {
                            self.status = "底图截图失败（state=\(state)），稍后重试"
                            return
                        }
                        self.encodeAndSend(img, center: center, gcj: gcj)
                    }
                }
            }
        }
    }

    /// 根据目标视野宽度算高德 zoomLevel
    private func zoomForMeters(_ meters: Double, lat: Double, size: CGFloat) -> Double {
        let metersPerPixel = meters / Double(size)
        let latRad = lat * .pi / 180
        let z = log2(156543.03392 * cos(latRad) / metersPerPixel)
        return max(3, min(19, z))
    }

    private func buildOffscreenIfNeeded() {
        if offscreen != nil { return }
        let m = MAMapView(frame: CGRect(x: 0, y: 0, width: shotSize, height: shotSize))
        m.mapType = .standard
        m.showsUserLocation = false
        m.isZoomEnabled = false; m.isScrollEnabled = false; m.isRotateEnabled = false
        m.showsCompass = false; m.showsScale = false
        m.zoomLevel = 15
        class_addProtocol(MapFeeder.self, MAMapViewDelegate.self)
        m.delegate = (self as AnyObject) as? MAMapViewDelegate
        self.offscreen = m
        // 挂到 window 上才能保证瓦片真正渲染（高德 SDK 需要视图在层级里）。
        // 注意：不能 isHidden=true 或放到屏幕外，UIKit 会跳过绘制、高德可能不拉瓦片；
        // 用极低 alpha + 禁用交互代替，既不遮挡界面也不吃掉触摸。
        let v = UIView(frame: CGRect(x: 0, y: 0, width: shotSize, height: shotSize))
        v.addSubview(m)
        v.alpha = 0.01
        v.isUserInteractionEnabled = false
        let win = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        win?.addSubview(v)
        self.container = v
    }

    /// 截图 → 语义网格 → 'M' bulk 包
    private func encodeAndSend(_ image: UIImage, center: CLLocationCoordinate2D, gcj: (lat: Double, lng: Double)) {
        let n = N
        guard let grid = classify(image, n: n) else { fetching = false; return }

        var payload = Data()
        payload.append(contentsOf: [1])                       // version
        payload.append(contentsOf: u16(UInt16(n)))             // grid N
        payload.append(contentsOf: u16(UInt16(metersPerCell * 10))) // 每格分米
        payload.append(contentsOf: i32(Int32((gcj.lat * 1e6).rounded())))
        payload.append(contentsOf: i32(Int32((gcj.lng * 1e6).rounded())))
        payload.append(contentsOf: grid)                      // n*n 语义类

        mapId &+= 1
        let packetSize = 180                                  // 每包含 180 字节有效数据
        var off = 0, seq = 0
        var parts: [[UInt8]] = []
        let total = payload.count
        let partCount = (total + packetSize - 1) / packetSize
        while off < total {
            let len = min(packetSize, total - off)
            var p = [UInt8]()
            p.append(0x4D)                                    // 'M' bulk
            p.append(UInt8(TYPE_MAP))
            p.append(mapId)
            p.append(contentsOf: u16(UInt16(partCount)))
            p.append(contentsOf: u16(UInt16(seq)))
            p.append(contentsOf: u32(UInt32(total)))
            p.append(contentsOf: u32(UInt32(off)))
            p.append(contentsOf: payload[off..<(off + len)])
            parts.append(p)
            off += len; seq += 1
        }
        ble.sendMapBulk(parts)
        awaitingConfirm = true
        status = "底图：已排队 \(partCount) 包，等待圆屏确认"
        lastSendAt = Date()
        fetching = false
    }

    /// 把高德截图按颜色分成语义类：0背景 1普通道路 2主干道 3水域 4绿地 5建筑 6文字/高亮
    private func classify(_ image: UIImage, n: Int) -> [UInt8]? {
        guard let cg = image.cgImage else { return nil }
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8,
                                  bytesPerRow: n * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var grid = [UInt8](repeating: 0, count: n * n)
        for i in 0..<(n * n) {
            let r = Int(px[i * 4]), g = Int(px[i * 4 + 1]), b = Int(px[i * 4 + 2])
            let mx = max(r, g, b), mn = min(r, g, b)
            let spread = mx - mn
            if b > r + 12 && b > g + 4 && b > 110 {
                grid[i] = 3                                     // 水域：偏蓝
            } else if g > r + 6 && g > b + 6 {
                grid[i] = 4                                     // 绿地：偏绿
            } else if mx > 235 && spread < 18 {
                grid[i] = 2                                     // 主干道：近白
            } else if mx > 205 && spread < 40 {
                grid[i] = 1                                     // 普通道路：浅灰
            } else if r > g + 8 && g > b + 4 && r > 150 {
                grid[i] = 5                                     // 建筑：米黄
            } else if mx > 120 && spread > 60 {
                grid[i] = 6                                     // 文字/POI 高亮
            } else {
                grid[i] = 0                                     // 背景
            }
        }
        return grid
    }

    // MARK: - 小工具
    private func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
    private func u32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)] }
    private func i32(_ v: Int32) -> [UInt8] { u32(UInt32(bitPattern: v)) }
}

// MAMapView 截图失败回调占位（避免 unrecognized selector）
extension MapFeeder {
    @objc(mapLoadFailed:error:)
    func mapLoadFailed(_ map: MAMapView, error: NSError) {}
    @objc(mapView:didFailLoadingWithError:)
    func mapView(_ map: MAMapView, didFailLoadingWithError error: NSError) {}
}
