import SwiftUI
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
    let onNight: () -> Void
    let onSettings: () -> Void
    let onEnd: () -> Void
    let onPause: () -> Void
    let onCycleSpeed: () -> Void
    let onTraffic: () -> Void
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
        Button("切换路况颜色", action: onTraffic)
        Button("退出导航", role: .destructive, action: onEnd)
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
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("当前时速 \(max(0, readout.speed)) 公里每小时")
                barButton("全览／跟随", systemImage: "map", action: onOverview)
                barButton(muted ? "取消静音" : "静音",
                          systemImage: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                          action: onMute)
                barButton(night ? "白天" : "夜间",
                          systemImage: night ? "moon.fill" : "moon", action: onNight)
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

// MARK: - 导航中页面
struct PeekNaviScreen: View {
    @ObservedObject var router = RoutePlanner.shared
    @ObservedObject var settings = ScreenSettings.shared
    @StateObject private var drive = PeekDriveController()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmClose = false
    @State private var panelHeights = PeekPanelHeights()

    private var nightMap: Bool {
        settings.night == 2 || (settings.night == 0 && colorScheme == .dark)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomTrailing) {
                PeekDriveViewRep(
                    controller: drive, night: nightMap,
                    edgePadding: PeekHudLayout.mapEdgeInsets(
                        panelTop: panelHeights.top, panelBottom: panelHeights.bottom,
                        safeTop: geo.safeAreaInsets.top, safeBottom: geo.safeAreaInsets.bottom))
                    .ignoresSafeArea()

                PeekNavOverlay(readout: readout, muted: router.voiceMuted, night: nightMap,
                               onOverview: drive.toggleOverview,
                               onMute: { router.voiceMuted.toggle() },
                               onNight: { settings.night = nightMap ? 1 : 2 },
                               onSettings: { dismiss() },
                               onEnd: exitNavi,
                               onPause: { router.toggleSimulationPause() },
                               onCycleSpeed: { router.cycleSimulationSpeed() },
                               onTraffic: { drive.toggleTraffic() },
                               onLayout: { panelHeights = $0 })
            }
        }
        .onAppear { drive.onClose = { confirmClose = true } }
        .alert("退出导航？", isPresented: $confirmClose) {
            Button("退出导航", role: .destructive) { exitNavi() }
            Button("继续导航", role: .cancel) {}
        }
        .onChange(of: router.showNaviScreen) { now in if !now { dismiss() } }
        .confirmationDialog("导航选项", isPresented: $drive.showMore, titleVisibility: .hidden) {
            Button(drive.isOverview ? "回到车头跟随" : "看全程") { drive.toggleOverview() }
            Button(drive.trafficOn ? "关掉路况颜色" : "显示路况颜色") { drive.toggleTraffic() }
            Button("返回首页修改设置") { dismiss() }
            Button("退出导航", role: .destructive) { exitNavi() }
            Button("取消", role: .cancel) {}
        }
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
        if s.contains("偏航") || s.contains("拥堵") || s.contains("失败") || s.contains("规划") { return s }
        // SDK 首帧还没到时明确显示原因，不把「—」当成正常状态糊过去
        if !router.naviInfoReceived { return "等待高德导航数据 · 检查定位或改用模拟导航" }
        return router.simulating ? "模拟导航 · \(router.simSpeed) km/h" : ""
    }
    private func exitNavi() {
        router.dismissArrival()
        router.end()
        dismiss()
    }
}
