import SwiftUI
import ObjectiveC
import AMapNaviKit

// ============================================================================
// 导航中界面：照 MotoNav 的 NaviScreen 布局重做（AMapNaviDriveView 全屏底图 +
// 自绘顶部诱导卡 / 右侧全程光柱 / 静音 / 设置 / 长按退出导航）。
// 数据来源是 MotoPeek 自己的 RoutePlanner（AMapNaviDriveManager 回调），
// 不引入 MotoNav 的 NaviBridge / Settings / AppTheme，避免整套状态机一起搬过来。
// 高德 SDK 坑：delegate 协议要在运行时用 class_addProtocol 登记（同 MotoNav）。
// ============================================================================

final class PeekDriveController: NSObject, ObservableObject {
    weak var view: AMapNaviDriveView?
    var edgePadding = UIEdgeInsets.zero
    var onClose: (() -> Void)?
    var onMore: (() -> Void)?

    var asDelegate: AMapNaviDriveViewDelegate? {
        class_addProtocol(PeekDriveController.self, AMapNaviDriveViewDelegate.self)
        return (self as AnyObject) as? AMapNaviDriveViewDelegate
    }
    @objc(driveViewCloseButtonClicked:)
    func closeTapped(_ v: AMapNaviDriveView) { onClose?() }
    @objc(driveViewMoreButtonClicked:)
    func moreTapped(_ v: AMapNaviDriveView) { onMore?() }
    @objc(driveViewEdgePadding:)
    func mapPadding(_ v: AMapNaviDriveView) -> UIEdgeInsets { edgePadding }

    func toggleOverview() {
        guard let v = view else { return }
        v.showMode = v.showMode == .overview ? .carPositionLocked : .overview
    }
    func toggleTraffic() { view?.mapShowTraffic.toggle() }
}

struct PeekDriveViewRep: UIViewRepresentable {
    let controller: PeekDriveController
    var edgePadding = UIEdgeInsets.zero

    func makeUIView(context: Context) -> AMapNaviDriveView {
        let v = AMapNaviDriveView(frame: .zero)
        v.delegate = controller.asDelegate
        v.showUIElements = false            // 高德自带顶卡/底栏/logo/光柱全隐藏，改由本文件自绘
        v.screenAnchor = CGPoint(x: 0.5, y: 0.72)
        v.showTrafficLightView = true
        controller.view = v
        controller.edgePadding = edgePadding
        AMapNaviDriveManager.sharedInstance().addDataRepresentative(v)
        return v
    }
    func updateUIView(_ v: AMapNaviDriveView, context: Context) {
        controller.edgePadding = edgePadding
        if v.bounds.height > 0 {
            let visible = max(0, v.bounds.height - edgePadding.top - edgePadding.bottom)
            let a = CGPoint(x: 0.5, y: min(0.85, max(0.15, (edgePadding.top + visible * 0.6) / v.bounds.height)))
            if v.screenAnchor != a { v.screenAnchor = a }
        }
    }
    static func dismantleUIView(_ uiView: AMapNaviDriveView, coordinator: ()) {
        AMapNaviDriveManager.sharedInstance().removeDataRepresentative(uiView)
    }
}

struct PeekNaviScreen: View {
    @ObservedObject var router = RoutePlanner.shared
    @StateObject private var drive = PeekDriveController()
    @Environment(\.dismiss) private var dismiss
    @State private var muted = false
    @State private var holding = false
    @State private var holdHint = false
    @State private var showMore = false
    @State private var topH: CGFloat = 0
    @State private var bottomH: CGFloat = 0

    private let blue = Color(red: 0.0, green: 0.48, blue: 1.0)
    private let card = Color(white: 0.11).opacity(0.94)

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                PeekDriveViewRep(controller: drive,
                                 edgePadding: UIEdgeInsets(top: topH + geo.safeAreaInsets.top + 16,
                                                           left: 16,
                                                           bottom: bottomH + geo.safeAreaInsets.bottom + 16,
                                                           right: 16))
                    .ignoresSafeArea()

                // 右侧全程进度光柱（MotoNav 同位置）
                HStack {
                    Spacer()
                    VStack(spacing: 6) {
                        Capsule().fill(Color.green.opacity(0.92)).frame(width: 14, height: geo.size.height * 0.52)
                        Image(systemName: "arrowtriangle.up.fill").font(.caption2).foregroundColor(.blue)
                        Text("全 程").font(.caption2).foregroundColor(.secondary)
                    }.padding(.trailing, 8)
                }
                .padding(.top, topH + geo.safeAreaInsets.top + 26)
                .allowsHitTesting(false)

                VStack(spacing: 12) {
                    topCard
                        .background(GeometryReader { g in
                            Color.clear.preference(key: PeekTopHeightKey.self, value: g.size.height)
                        })
                    Spacer()
                    middleRow
                    bottomBar
                        .background(GeometryReader { g in
                            Color.clear.preference(key: PeekBottomHeightKey.self, value: g.size.height)
                        })
                }
                .padding(.horizontal, 16)
                .padding(.top, geo.safeAreaInsets.top + 8)
                .padding(.bottom, geo.safeAreaInsets.bottom + 12)
            }
            .onPreferenceChange(PeekTopHeightKey.self) { topH = $0 }
            .onPreferenceChange(PeekBottomHeightKey.self) { bottomH = $0 }
        }
        .onAppear {
            drive.onClose = { dismiss() }
            drive.onMore = { showMore = true }
        }
        .confirmationDialog("导航选项", isPresented: $showMore, titleVisibility: .hidden) {
            Button(drive.view?.showMode == .overview ? "回到车头跟随" : "看全程") { drive.toggleOverview() }
            Button("切换路况颜色") { drive.toggleTraffic() }
            Button("返回设置（导航继续）") { dismiss() }
            Button("退出导航", role: .destructive) { router.end(); dismiss() }
            Button("取消", role: .cancel) {}
        }
        .onChange(of: router.navigating) { now in if !now { dismiss() } }
    }

    // 顶部诱导卡：蓝色转向块 + 距离/动作 + 到达时间/剩余里程
    private var topCard: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(blue)
                Image(systemName: turnSymbol).font(.title2.bold()).foregroundColor(.white)
            }.frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 4) {
                Text(turnDistanceText).font(.title2.weight(.heavy)).lineLimit(1).minimumScaleFactor(0.6)
                Text(router.naviInstruction.isEmpty ? "沿路线前进" : router.naviInstruction)
                    .font(.subheadline).foregroundColor(.white.opacity(0.65)).lineLimit(2)
            }
            Spacer(minLength: 2)
            VStack(alignment: .trailing, spacing: 4) {
                Text("\(router.naviETA) 到达").font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                Text(remainLine).font(.caption).foregroundColor(.white.opacity(0.65)).lineLimit(1)
            }
        }
        .foregroundColor(.white)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 20).fill(card))
    }

    private var middleRow: some View {
        HStack {
            Button { muted.toggle() } label: {
                Label(muted ? "已静音" : "语音开", systemImage: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.subheadline).foregroundColor(blue)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Capsule().fill(blue.opacity(0.14)))
            }
            Spacer()
            Button { dismiss() } label: {
                Label("设置", systemImage: "gearshape")
                    .font(.subheadline).foregroundColor(.primary)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Capsule().fill(Color(white: 0.86).opacity(0.92)))
            }
        }
    }

    private var bottomBar: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color(white: 0.88).opacity(0.94))
            GeometryReader { g in
                Capsule().fill(Color.red.opacity(0.28))
                    .frame(width: holding ? g.size.width : 0)
                    .animation(holding ? .linear(duration: 0.6) : .easeOut(duration: 0.15), value: holding)
            }
            HStack(spacing: 6) {
                Text(holdHint ? "要长按才能结束" : (holding ? "松手取消" : "长按"))
                    .font(.headline)
                Text("退出导航").font(.headline).foregroundColor(.red)
            }.frame(maxWidth: .infinity)
        }
        .frame(height: 52).clipShape(Capsule()).contentShape(Capsule())
        .onTapGesture {
            holdHint = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { holdHint = false }
        }
        .onLongPressGesture(minimumDuration: 0.6, pressing: { holding = $0 }) {
            holding = false
            router.end()
            dismiss()
        }
    }

    // MARK: - 数据格式化
    private var turnSymbol: String {
        switch router.naviTurnDir {
        case "L": return "arrow.turn.up.left"
        case "R": return "arrow.turn.up.right"
        case "SL": return "arrow.up.left"
        case "SR": return "arrow.up.right"
        case "U": return "arrow.uturn.down"
        case "A": return "mappin.and.ellipse"
        default: return "arrow.up"
        }
    }
    private var turnDistanceText: String {
        let m = router.naviTurnMeters
        guard m >= 0 else { return "准备出发" }
        return m >= 1000 ? String(format: "%.1fkm 进入", Double(m) / 1000) : "\(m) 米进入"
    }
    private var remainLine: String {
        let m = router.naviRemainMeters, s = router.naviRemainSeconds
        let d = m >= 0 ? (m >= 1000 ? String(format: "%.1fkm", Double(m) / 1000) : "\(m)m") : "—"
        let t = s > 0 ? "\((s + 30) / 60) 分" : "—"
        return "剩余 \(d) · \(t)"
    }
}

private struct PeekTopHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct PeekBottomHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
