import SwiftUI
import UIKit
import CoreLocation
import ObjectiveC
import AMapNaviKit

// ============================================================================
// 导航中界面：对齐 MotoNav 的 NaviScreen / NavigationOverlay 布局。
//   · AMapNaviDriveView 全屏底图，showUIElements=false 隐藏高德自带 UI
//   · 一张紧凑深色顶卡（转向图标 / 距离 / 动作 / 道路名 / 剩余 / ETA / 车道图 / 路口图 / 状态条）
//   · 底部一整块玻璃控制栏（时速 / 全览跟随 / 静音 / 夜间 / 更多 + 长按结束）
//   · 到达卡片、更多菜单、地图可视区域内缩与自车锚点公式同 MotoNav
// 数据源是 MotoPeek 的 RoutePlanner，不引入 MotoNav 的 NaviBridge / Settings / AppTheme 状态机。
// 高德 SDK 坑：delegate 协议要在运行时用 class_addProtocol 登记（同 MotoNav）。
// ============================================================================

// MARK: - 配色（MotoNav AppTheme 的 HUD 语义色；其历史别名 pink 现在就是系统蓝）
private enum PeekHud {
    static let accent = Color(red: 0.000, green: 0.478, blue: 1.000)      // #007AFF
    static let card = Color.black.opacity(0.78)
    static let sub = Color.white.opacity(0.62)
    static let red = Color(red: 1.000, green: 0.231, blue: 0.188)
    static let secondaryFill = Color(UIColor { t in
        t.userInterfaceStyle == .dark
            ? UIColor(red: 0.227, green: 0.227, blue: 0.235, alpha: 1)
            : UIColor(red: 0.898, green: 0.898, blue: 0.918, alpha: 1)
    })
}

// MARK: - HUD 数据（对应 MotoNav 的 NavigationReadout）
struct PeekNaviReadout {
    var direction: String
    var turnMetres: Int
    var instruction: String
    var status: String
    var speed: Int
    var remaining: Int
    var remainingSeconds: Int
    var simulation: Bool
    var paused: Bool
    var simulationSpeed: Int
    var arrived: Bool
    var laneImage: UIImage?
    var crossImage: UIImage?

    var turn: (symbol: String, label: String) {
        switch direction {
        case "L": return ("arrow.turn.up.left", "左转")
        case "R": return ("arrow.turn.up.right", "右转")
        case "SL": return ("arrow.up.left", "左前方")
        case "SR": return ("arrow.up.right", "右前方")
        case "U": return ("arrow.uturn.down", "掉头")
        case "A": return ("mappin.and.ellipse", "前方目的地")
        default: return ("arrow.up", "直行")
        }
    }
    /// 缺失数据显示「—」，不填充虚构提示
    var turnDistanceText: String {
        guard turnMetres >= 0 else { return "—" }
        return turnMetres >= 1000 ? String(format: "%.1f 公里", Double(turnMetres) / 1000) : "\(turnMetres) 米"
    }
    var remainingText: String { remaining >= 0 ? "剩余 \(PeekNaviReadout.dist(remaining))" : "剩余 —" }
    var etaText: String {
        guard remainingSeconds > 0 else { return "到达时间 —" }
        let m = max(1, (remainingSeconds + 30) / 60)
        return m >= 60 ? "约 \(m / 60) 小时 \(m % 60) 分 到" : "约 \(m) 分钟 到"
    }
    static func dist(_ m: Int) -> String {
        m >= 1000 ? String(format: "%.1f 公里", Double(m) / 1000) : "\(m) 米"
    }
}

// MARK: - 统一 HUD 布局（纯函数，与 MotoNav 的 NaviHudLayout 同一公式）
private enum PeekHudLayout {
    static func mapEdgeInsets(panelTop: CGFloat, panelBottom: CGFloat,
                              safeTop: CGFloat, safeBottom: CGFloat,
                              margin: CGFloat = 16) -> UIEdgeInsets {
        UIEdgeInsets(top: panelTop + safeTop + margin, left: margin,
                     bottom: panelBottom + safeBottom + margin, right: margin)
    }
    static func carAnchor(boundsHeight: CGFloat, padding: UIEdgeInsets) -> CGPoint {
        guard boundsHeight > 0 else { return CGPoint(x: 0.5, y: 0.72) }
        let visible = max(0, boundsHeight - padding.top - padding.bottom)
        let y = (padding.top + visible * 0.6) / boundsHeight
        return CGPoint(x: 0.5, y: min(0.85, max(0.15, y)))
    }
}

struct PeekPanelHeights: Equatable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}
struct PeekPanelHeightKey: PreferenceKey {
    static let defaultValue = PeekPanelHeights()
    static func reduce(value: inout PeekPanelHeights, nextValue: () -> PeekPanelHeights) {
        let n = nextValue()
        value.top = max(value.top, n.top)
        value.bottom = max(value.bottom, n.bottom)
    }
}

// MARK: - 覆盖层（对应 MotoNav 的 NavigationOverlay）
struct PeekNavOverlay: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let readout: PeekNaviReadout
    let muted: Bool
    let night: Bool
    let onOverview: () -> Void
    let onMute: () -> Void
    let nightMode: Int                 // v1.0.38：0自动 / 1白天 / 2夜间，与圆屏设置共用
    let onNight: (Int) -> Void
    let onSettings: () -> Void          // 收起 HUD，导航继续（同 MotoNav）
    let onEnd: () -> Void
    let onPause: () -> Void
    let onCycleSpeed: () -> Void
    var onShowNativeUI: (() -> Void)? = nil
    let onLayout: (PeekPanelHeights) -> Void

    @State private var holding = false
    @State private var holdHint = false
    @State private var confirmEnd = false
    @State private var showMore = false

    var body: some View {
        ZStack {
            if readout.arrived {
                VStack(spacing: 18) {
                    Image(systemName: "flag.checkered").font(.system(size: 40, weight: .bold))
                        .foregroundColor(PeekHud.accent)
                    Text("已到达目的地").font(.title.bold())
                    Button("返回首页", action: onEnd).frame(minHeight: 44)
                }
                .padding(30)
                .background(RoundedRectangle(cornerRadius: 22).fill(PeekHud.card))
            } else {
                VStack(spacing: 12) {
                    topCard
                    Spacer(minLength: 12)
                    bottomBar
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
        .foregroundColor(.white)
        .tint(PeekHud.accent)
        .onPreferenceChange(PeekPanelHeightKey.self, perform: onLayout)
        .confirmationDialog("导航选项", isPresented: $showMore, titleVisibility: .hidden) {
            moreMenu
        }
        .alert("结束导航？", isPresented: $confirmEnd) {
            Button("结束", role: .destructive, action: onEnd)
            Button("继续导航", role: .cancel) {}
        }
    }

    @ViewBuilder private var moreMenu: some View {
        if readout.simulation {
            Button(readout.paused ? "继续模拟" : "暂停模拟", action: onPause)
            Button("模拟车速 \(readout.simulationSpeed) km/h", action: onCycleSpeed)
        }
        Button("返回设置（导航继续）", action: onSettings)
        if let onShowNativeUI {
            Button("完整导航提示", action: onShowNativeUI)
        }
        Button("取消", role: .cancel) {}
    }

    /// 顶部单张紧凑卡片：方向图标、下次动作与距离、道路名、剩余里程与 ETA
    private var topCard: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 8) {
                    HStack(spacing: 14) {
                        Image(systemName: readout.turn.symbol)
                            .font(.largeTitle.weight(.bold))
                            .foregroundColor(PeekHud.accent)
                            .frame(minWidth: 44)
                            .accessibilityLabel(readout.turn.label)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(readout.turnDistanceText)
                                    .font(.title2.weight(.heavy)).lineLimit(1).minimumScaleFactor(0.6)
                                Text(readout.turn.label)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(PeekHud.sub)
                            }
                            Text(readout.instruction.isEmpty ? "沿路线前进" : readout.instruction)
                                .font(.subheadline).lineLimit(2)
                            HStack(spacing: 14) {
                                Label(readout.remainingText,
                                      systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                                Label(readout.etaText, systemImage: "clock")
                            }
                            .font(.caption).foregroundColor(PeekHud.sub)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 20).fill(PeekHud.card))
                    if verticalSizeClass != .compact { guidanceImages }
                }
                if verticalSizeClass == .compact,
                   readout.laneImage != nil || readout.crossImage != nil {
                    guidanceImages.frame(maxWidth: 150)
                }
            }
            if !readout.status.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                    Text(readout.status).lineLimit(2)
                }
                .font(.caption).foregroundColor(PeekHud.sub)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(PeekHud.card))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(GeometryReader { g in
            Color.clear.preference(key: PeekPanelHeightKey.self,
                                   value: PeekPanelHeights(top: g.size.height))
        })
    }

    @ViewBuilder private var guidanceImages: some View {
        VStack(spacing: 8) {
            if let lane = readout.laneImage {
                Image(uiImage: lane).resizable().scaledToFit()
                    .frame(maxHeight: verticalSizeClass == .compact ? 28 : 52)
                    .padding(10).frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 14).fill(PeekHud.card))
                    .accessibilityLabel("前方车道，亮色箭头为推荐方向")
            }
            if let cross = readout.crossImage {
                Image(uiImage: cross).resizable().scaledToFit()
                    .frame(maxHeight: verticalSizeClass == .compact ? 64 : 130)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel("前方路口放大图")
            }
        }
    }

    /// 底部轻量玻璃控制栏：速度、全览／跟随、静音、夜间、更多；结束保持独立长按操作
    private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 2) {
                VStack(spacing: 0) {
                    Text("\(max(0, readout.speed))")
                        .font(.title3.weight(.bold).monospacedDigit()).lineLimit(1)
                    Text("km/h").font(.caption2).foregroundColor(PeekHud.sub)
                }
                .frame(minWidth: 48)
                // v1.0.36：模拟导航时直接点速度数字即可循环 60/100/120 km/h，
                // 不用再进「更多」菜单（用户反馈 120km/h 点了没反应）。
                .contentShape(Rectangle())
                .onTapGesture { if readout.simulation { onCycleSpeed() } }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("当前时速 \(max(0, readout.speed)) 公里每小时")
                barButton("全览／跟随", systemImage: "map", action: onOverview)
                barButton(muted ? "取消静音" : "静音",
                          systemImage: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                          action: onMute)
                // v1.0.38：导航页原来只有「夜间/白天」两态，点了还会把设置
                // 直接改成手动值，丢掉自动选项。现在与设置共用同一份 night 模式，
                // 自动按早7点前/晚5:30后切换，圆屏与手机地图同步变色。
                barNightMenu(mode: nightMode, onSelect: onNight)
                barButton("更多", systemImage: "ellipsis") { showMore = true }
            }
            endButton
        }
        .padding(14)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 22).fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 22).fill(PeekHud.card)
            }
        )
        .background(GeometryReader { g in
            Color.clear.preference(key: PeekPanelHeightKey.self,
                                   value: PeekPanelHeights(bottom: g.size.height))
        })
    }

    private func barButton(_ title: String, systemImage: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage).font(.body)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 夜间三态菜单：自动 / 白天 / 夜间，样式与 barButton 一致
    private func barNightMenu(mode: Int, onSelect: @escaping (Int) -> Void) -> some View {
        let names = ["自动", "白天", "夜间"]
        let icons = ["moon", "sun.max", "moon.fill"]
        return Menu {
            ForEach(0..<3, id: \.self) { i in
                Button {
                    onSelect(i)
                } label: {
                    if mode == i { Label(names[i], systemImage: "checkmark") }
                    else { Text(names[i]) }
                }
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icons[max(0, min(2, mode))]).font(.body)
                Text(names[max(0, min(2, mode))]).font(.caption2).lineLimit(1).minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var endButton: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(PeekHud.secondaryFill.opacity(0.92))
            GeometryReader { g in
                Capsule().fill(PeekHud.red.opacity(0.55))
                    .frame(width: holding ? g.size.width : 0)
                    .animation(holding ? .linear(duration: 0.6) : .easeOut(duration: 0.15),
                               value: holding)
            }
            Text(holdHint ? "要长按才能结束" : (holding ? "松手取消" : "长按结束导航"))
                .font(.headline).frame(maxWidth: .infinity)
        }
        .frame(height: 48).clipShape(Capsule()).contentShape(Capsule())
        .onTapGesture {
            holdHint = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { holdHint = false }
        }
        .onLongPressGesture(minimumDuration: 0.6, pressing: { holding = $0 }) {
            holding = false
            onEnd()
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("结束导航")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { confirmEnd = true }
    }
}

// MARK: - 高德导航视图（同 MotoNav 的 DriveViewController / AMapDriveViewRep）
final class PeekDriveController: NSObject, ObservableObject {
    weak var view: AMapNaviDriveView?
    var edgePadding = UIEdgeInsets.zero
    var onClose: (() -> Void)?
    @Published var showMore = false

    var asDelegate: AMapNaviDriveViewDelegate? {
        class_addProtocol(PeekDriveController.self, AMapNaviDriveViewDelegate.self)
        return (self as AnyObject) as? AMapNaviDriveViewDelegate
    }
    @objc(driveViewCloseButtonClicked:)
    func closeTapped(_ v: AMapNaviDriveView) { onClose?() }
    @objc(driveViewMoreButtonClicked:)
    func moreTapped(_ v: AMapNaviDriveView) { showMore = true }
    @objc(driveViewEdgePadding:)
    func mapPadding(_ v: AMapNaviDriveView) -> UIEdgeInsets { edgePadding }

    var isOverview: Bool { view?.showMode == .overview }
    func toggleOverview() {
        guard let v = view else { return }
        v.showMode = v.showMode == .overview ? .carPositionLocked : .overview
    }
    var trafficOn: Bool { view?.mapShowTraffic ?? true }
    func toggleTraffic() { view?.mapShowTraffic.toggle() }
}

struct PeekDriveViewRep: UIViewRepresentable {
    let controller: PeekDriveController
    let night: Bool
    var edgePadding = UIEdgeInsets.zero

    func makeUIView(context: Context) -> AMapNaviDriveView {
        let v = AMapNaviDriveView(frame: .zero)
        v.delegate = controller.asDelegate
        v.mapViewModeType = night ? .night : .day
        v.showUIElements = false            // 高德自带顶卡/底栏/logo/光柱全隐藏，由 HUD 自绘
        v.screenAnchor = CGPoint(x: 0.5, y: 0.72)
        v.showTrafficLightView = true
        controller.view = v
        updateUIView(v, context: context)
        AMapNaviDriveManager.sharedInstance().addDataRepresentative(v)
        return v
    }
    func updateUIView(_ v: AMapNaviDriveView, context: Context) {
        let mode: AMapNaviViewMapModeType = night ? .night : .day
        if v.mapViewModeType != mode { v.mapViewModeType = mode }
        if v.showUIElements { v.showUIElements = false }
        if v.showCrossImage { v.showCrossImage = false }   // 路口图由 HUD 自绘
        let changed = controller.edgePadding != edgePadding
        controller.edgePadding = edgePadding
        if v.bounds.height > 0 {
            let anchor = PeekHudLayout.carAnchor(boundsHeight: v.bounds.height, padding: edgePadding)
            if v.screenAnchor != anchor { v.screenAnchor = anchor }
        }
        if changed, v.showMode == .overview {
            v.updateRoutePolylineInTheVisualRangeWhenTheShowModeIsOverview()
        }
    }
    static func dismantleUIView(_ uiView: AMapNaviDriveView, coordinator: ()) {
        AMapNaviDriveManager.sharedInstance().removeDataRepresentative(uiView)
    }
}

// MARK: - 摩托路线手机端自绘导航视图
// 高德 iOS SDK 没有摩托算路/摩托导航视图，摩托方案走网页抓到的真实折线。
// SDK 的 AMapNaviDriveView 没收到路线，只会显示空底图；这里用 MAMapView 自己画
// 路线、车标和终点，车标位置由 RoutePlanner.motorRender 每帧更新。
struct PeekMotorMapView: UIViewRepresentable {
    @ObservedObject var router: RoutePlanner
    let night: Bool
    let heading: Double
    // v1.0.36：摩托导航页的「全览／跟随」之前绑在高德 AMapNaviDriveView 上，
    // 而摩托页根本没创建那个视图（drive.view == nil），按钮点了完全空转。
    let overview: Bool

    func makeUIView(context: Context) -> MAMapView {
        let m = MAMapView(frame: .zero)
        m.mapType = night ? .standardNight : .standard
        m.showsUserLocation = false              // 用自己的箭头车标，避免和蓝点重影
        m.isShowTraffic = true
        // 同 MotoNav 导航视图：地图可拖/可缩放/可旋转。
        // 之前三项全关，用户在导航页上下左右完全拖不动；这里放开后，
        // updateUIView 只在首次添加车标时 setCenter 一次，不会把用户的拖动拉回。
        m.isZoomEnabled = true
        m.isScrollEnabled = true
        m.isRotateEnabled = true
        m.showsCompass = false
        m.showsScale = false
        m.zoomLevel = 16.2
        m.delegate = context.coordinator.asDelegate
        return m
    }

    func updateUIView(_ m: MAMapView, context: Context) {
        let c = context.coordinator
        // v1.0.36：夜间切换之前只在 makeUIView 设一次 mapType，之后点「夜间/白天」
        // settings.night 变了、SwiftUI 重算 night，但地图样式永远不跟着换 —— 按钮看似无效。
        let wanted: MAMapType = night ? .standardNight : .standard
        if m.mapType != wanted { m.mapType = wanted }
        // 全览模式：一次性把整条路线收入视野，且不再每帧把中心拉回车标。
        // 切回跟随时恢复 setCenter。用 coordinator 记住状态，避免每帧重复 showOverlays。
        if overview != c.overview {
            c.overview = overview
            if overview {
                m.showOverlays(m.overlays ?? [], edgePadding: UIEdgeInsets(top: 60, left: 30, bottom: 90, right: 30), animated: true)
            } else {
                // v1.0.37 切回跟随必须把缩放级别恢复到导航级别。
                // 全览时 showOverlays 会把 zoomLevel 缩到能容纳整条路线（约 10~14），
                // 而下面 setCenter 只挪中心、不改 zoom —— 只写 setCenter 就会出现
                // 「按钮变成跟随了，但画面还是全览那个缩小视野」。
                m.zoomLevel = 16.2
            }
        }
        let coords = router.mapCoords
        // 关键：不能用整条路线拼字符串当 key —— 摩托路线几千个点，每帧拼一次会卡死主线程，
        // 连带 BLE 的 #p 位姿发不出去，圆屏车标也跟着几秒才动一下（两端同时卡的根因）。
        // 用点数和首尾点做指纹即可：路线变化必定改变点数或端点。
        let key: String
        if coords.count >= 2, let first = coords.first, let last = coords.last {
            key = "\(coords.count)|\(first.latitude),\(first.longitude)|\(last.latitude),\(last.longitude)"
        } else {
            key = "\(coords.count)|empty"
        }
        if c.routeKey != key {
            c.routeKey = key
            if let old = m.overlays { m.removeOverlays(old) }
            let oldPins = (m.annotations ?? []).compactMap { $0 as? MAPointAnnotation }
            if !oldPins.isEmpty { m.removeAnnotations(oldPins) }
            c.carAdded = false
            c.carView = nil

            if coords.count >= 2 {
                var points = coords
                if let line = MAPolyline(coordinates: &points, count: UInt(points.count)) {
                    m.addOverlays([line])
                }
            }
            if let dest = router.destCoord {
                c.destination.coordinate = dest
                c.destination.title = "目的地"
                m.addAnnotation(c.destination)
            }
            // 仅全览态才把整条路线收入视野：跟随态下刷新路线不应把已放大的
            // 导航视野又缩回全览（否则同样会「变成跟随但画面没放大」）。
            if overview, coords.count >= 2 {
                m.showOverlays(m.overlays ?? [], edgePadding: UIEdgeInsets(top: 60, left: 30, bottom: 90, right: 30), animated: false)
            }
        }
        if let pos = router.myCoord {
            // v1.0.34：恢复导航跟随。之前为了「止卡顿」去掉每帧 setCenter，
            // 结果手机端地图视角不跟车标走，箭头很快跑到屏幕边缘。
            // 真正的卡顿根因是折线点稀疏（已用 MotorRoute.at 插值修掉），
            // setCenter 不是瓶颈，这里恢复每帧跟随 + 按航向旋转（车头朝上）。
            c.car.coordinate = pos
            if !c.carAdded {
                c.car.title = "当前位置"
                c.carAdded = true
            }
            m.addAnnotation(c.car)
            // 全览时不能每帧 setCenter，否则刚缩放好的全览视野立刻被拉回车标。
            if !overview { m.setCenter(pos, animated: false) }   // 视口跟着箭头走（北朝上，不转地图）
        }
        c.heading = heading
        // 北朝上地图：箭头按地理航向旋转，转弯时指向随之变化
        c.carView?.transform = CGAffineTransform(rotationAngle: CGFloat(heading * .pi / 180))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var routeKey = ""
        var carAdded = false
        var heading = 0.0
        var overview = false                       // v1.0.36 全览／跟随状态
        weak var carView: MAAnnotationView?
        let car = MAPointAnnotation()
        let destination = MAPointAnnotation()

        var asDelegate: MAMapViewDelegate? {
            class_addProtocol(Coordinator.self, MAMapViewDelegate.self)
            return (self as AnyObject) as? MAMapViewDelegate
        }

        @objc(mapView:viewForAnnotation:)
        func annotationView(_ m: MAMapView, annotation: MAAnnotation) -> MAAnnotationView? {
            if annotation === car {
                guard let v = (m.dequeueReusableAnnotationView(withIdentifier: "car")
                    ?? MAAnnotationView(annotation: annotation, reuseIdentifier: "car")) else { return nil }
                v.annotation = annotation
                v.image = Self.carIcon
                v.transform = CGAffineTransform(rotationAngle: CGFloat(heading * .pi / 180))
                carView = v
                return v
            }
            guard annotation === destination else { return nil }
            let v = (m.dequeueReusableAnnotationView(withIdentifier: "dest") as? MAPinAnnotationView)
                ?? MAPinAnnotationView(annotation: annotation, reuseIdentifier: "dest")
            v?.annotation = annotation
            v?.pinColor = .red
            v?.canShowCallout = false
            return v
        }

        @objc(mapView:rendererForOverlay:)
        func renderer(_ m: MAMapView, overlay: MAOverlay) -> MAOverlayRenderer? {
            guard let line = overlay as? MAPolyline, let r = MAPolylineRenderer(polyline: line) else { return nil }
            r.lineJoinType = kMALineJoinRound
            r.lineCapType = kMALineCapRound
            r.strokeColor = UIColor(red: 0, green: 0.48, blue: 1, alpha: 1)
            r.lineWidth = 8
            return r
        }

        /// 车标图只生成一次：插值后车标每 0.4s 更新，别在 viewForAnnotation 里反复重绘 UIImage
        private static let carIcon: UIImage = {
            let size = CGSize(width: 28, height: 36)
            return UIGraphicsImageRenderer(size: size).image { ctx in
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 14, y: 2))
                p.addLine(to: CGPoint(x: 26, y: 32))
                p.addLine(to: CGPoint(x: 14, y: 25))
                p.addLine(to: CGPoint(x: 2, y: 32))
                p.close()
                UIColor.systemBlue.setFill(); p.fill()
                UIColor.white.setStroke(); p.lineWidth = 2; p.stroke()
            }
        }()
    }
}

// MARK: - 导航中页面
struct PeekNaviScreen: View {
    @ObservedObject var router = RoutePlanner.shared
    @ObservedObject var settings = ScreenSettings.shared
    @StateObject private var drive = PeekDriveController()
    @Environment(\.dismiss) private var dismiss
    @State private var panelHeights = PeekPanelHeights()
    @State private var motorOverview = false      // v1.0.36 摩托页全览／跟随

    // v1.0.38：与圆屏设置共用 ScreenSettings.isNightActive（自动=早7点前/晚5:30后），
    // 不再用系统 colorScheme 另算一套，导航页与设置里的自动日夜真正联动。
    private var nightMap: Bool { settings.isNightActive }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if router.motorNavigating {
                        // 摩托真路线：高德 SDK 没有摩托视图，画自己的折线 + 车标
                        PeekMotorMapView(router: router, night: nightMap, heading: router.myHeading,
                                         overview: motorOverview)
                            .ignoresSafeArea()
                    } else {
                        PeekDriveViewRep(
                            controller: drive, night: nightMap,
                            edgePadding: PeekHudLayout.mapEdgeInsets(
                                panelTop: panelHeights.top, panelBottom: panelHeights.bottom,
                                safeTop: geo.safeAreaInsets.top, safeBottom: geo.safeAreaInsets.bottom))
                            .ignoresSafeArea()
                    }
                }

                PeekNavOverlay(readout: readout, muted: router.voiceMuted, night: nightMap,
                               nightMode: settings.night,
                               onOverview: {
                                   if router.motorNavigating { motorOverview.toggle() }
                                   else { drive.toggleOverview() }
                               },
                               onMute: { router.voiceMuted.toggle() },
                               onNight: { settings.night = $0 },
                               onSettings: hideOverlay,   // 同 MotoNav：只收起 HUD，导航继续
                               onEnd: exitNavi,
                               onPause: { router.toggleSimulationPause() },
                               onCycleSpeed: { router.cycleSimulationSpeed() },
                               onShowNativeUI: { drive.view?.showUIElements = true },
                               onLayout: { panelHeights = $0 })
            }
        }
        // 导航页出现后再启动 SDK：此时 AMapNaviDriveView 已注册 data representative，
        // 手机端才有路线折线和车标（之前先 start 再弹页，只有空底图 + HUD）。
        .onAppear {
            router.commitPendingStart()
            // 同 MotoNav：导航页在前台时暂停离屏截图，把主线程/高德渲染全让给
            // 手机端导航地图与 BLE #p 位姿，车标与拖动不再"几秒一跳"。
            MapFeeder.shared.setRenderingAvailable(false)
        }
        .onDisappear { MapFeeder.shared.setRenderingAvailable(true) }
        // 弹窗只挂在 PeekNavOverlay 一层：父层再挂 alert/dialog 会覆盖子层呈现。
        // showUIElements=false 时高德自带 close/more 按钮不存在，父层那套本来也用不到。
        .onChange(of: router.showNaviScreen) { now in if !now { dismiss() } }
    }

    private var readout: PeekNaviReadout {
        PeekNaviReadout(
            direction: router.naviTurnDir,
            turnMetres: router.naviTurnMeters,
            instruction: router.naviInstruction,
            status: specialStatus,
            speed: router.naviSpeedKmh,
            remaining: router.naviRemainMeters,
            remainingSeconds: router.naviRemainSeconds,
            simulation: router.simulating,
            paused: router.simulationPaused,
            simulationSpeed: router.simSpeed,
            arrived: router.showArrived,
            laneImage: router.naviLaneImage,
            crossImage: router.naviCrossImage)
    }
    /// 只在有真实特殊状态时显示状态条，普通导航中不虚构提示
    private var specialStatus: String {
        let s = router.status
        if s.contains("偏航") || s.contains("拥堵") || s.contains("失败")
            || s.contains("正在重新规划") || s.contains("没能开始") { return s }
        // SDK 首帧还没到时明确显示原因，不把「—」当成正常状态糊过去
        if !router.naviInfoReceived { return "等待高德导航数据 · 检查定位或改用模拟导航" }
        return router.simulating ? "模拟导航 · \(router.simSpeed) km/h" : ""
    }
    /// 同 MotoNav：收起导航 HUD，但 SDK 导航继续在后台跑，可从导航页「回到导航」恢复
    private func hideOverlay() {
        router.showNaviScreen = false
    }
    private func exitNavi() {
        router.dismissArrival()
        router.end()
        // 不显式 dismiss：showNaviScreen 置 false 后由 .onChange 统一收起，
        // 避免与 SwiftUI 自身的 fullScreenCover 呈现竞争导致界面残留。
    }
}
