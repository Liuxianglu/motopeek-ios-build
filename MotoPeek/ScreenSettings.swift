import Foundation
import SwiftUI

// ============================================================================
// 圆屏设置：7 项真功能，本地 UserDefaults 持久化 + BLE 下发固件生效。
// 参考 MotoNav「圆屏设置」页：位置预判 / 风格 / 转向提示 / HUD / 视角 / 清爽 / 夜间配色。
// 每次改动只下发对应的一条命令，连接建立时由 pushAll() 全量补发（固件重连也能恢复）。
// ============================================================================
final class ScreenSettings: ObservableObject {
    static let shared = ScreenSettings()
    private let ble = BleLink.shared
    private let ud = UserDefaults.standard

    // 位置预判（毫秒）：0=关闭 / 300=0.3秒 / 600=0.6秒
    @Published var lead: Int {
        didSet { ud.set(lead, forKey: "mp.lead"); send("#L,\(lead)") }
    }
    // 地图风格：0=罪恶都市 / 1=原版 / 2=极简 / 3=龙珠雷达
    @Published var style: Int {
        didSet { ud.set(style, forKey: "mp.style"); send("#t,\(style)"); onStyleChange?() }
    }
    // 转向提示（路口图片）：开/关
    @Published var turnHint: Bool {
        didSet { ud.set(turnHint, forKey: "mp.turn"); send("#TURN,\(turnHint ? 1 : 0)") }
    }
    // HUD 模式：隐藏小地图只留提示
    @Published var hud: Bool {
        didSet { ud.set(hud, forKey: "mp.hud"); send("#HUD,\(hud ? 1 : 0)") }
    }
    // 调整视角高低：随车速自动拉近/拉远
    @Published var viewZoom: Bool {
        didSet { ud.set(viewZoom, forKey: "mp.view"); send("#VIEW,\(viewZoom ? 1 : 0)") }
    }
    // 清爽模式：隐藏电子眼等辅助提示
    @Published var clean: Bool {
        didSet { ud.set(clean, forKey: "mp.clean"); send("#w,\(clean ? 1 : 0)") }
    }
    // 夜间配色：0=自动(日出日落) / 1=白天 / 2=夜间
    @Published var night: Int {
        didSet { ud.set(night, forKey: "mp.night"); send("#n,\(night)") }
    }

    /// 风格变化回调（地图底图需要重新按新风格截图/重绘）
    var onStyleChange: (() -> Void)?

    private init() {
        lead = Self.loadInt("mp.lead", 300)
        style = Self.loadInt("mp.style", 0)
        turnHint = Self.loadBool("mp.turn", true)
        hud = Self.loadBool("mp.hud", false)
        viewZoom = Self.loadBool("mp.view", false)
        clean = Self.loadBool("mp.clean", false)
        night = Self.loadInt("mp.night", 0)
    }

    private static func loadInt(_ k: String, _ def: Int) -> Int {
        UserDefaults.standard.object(forKey: k) == nil ? def : UserDefaults.standard.integer(forKey: k)
    }
    private static func loadBool(_ k: String, _ def: Bool) -> Bool {
        UserDefaults.standard.object(forKey: k) == nil ? def : UserDefaults.standard.bool(forKey: k)
    }
    private func send(_ s: String) { _ = ble.send(s) }

    /// 连接建立后全量补发，保证固件重连/换机后设置不丢
    func pushAll() {
        send("#L,\(lead)")
        send("#t,\(style)")
        send("#TURN,\(turnHint ? 1 : 0)")
        send("#HUD,\(hud ? 1 : 0)")
        send("#VIEW,\(viewZoom ? 1 : 0)")
        send("#w,\(clean ? 1 : 0)")
        send("#n,\(night)")
    }

    // MARK: - 文案（界面展示用）
    static let styleNames = ["罪恶都市", "原版", "极简黑白", "龙珠雷达"]
    static let styleDesc = [
        "霓虹配色、彩色路面与建筑（默认）",
        "高德原色底图，浅色白天风格",
        "仅保留道路网与路线，黑白配色",
        "绿色雷达 + 扫描线 + 距离圈"
    ]
    var styleName: String { ScreenSettings.styleNames[style] }
    var leadName: String { lead == 0 ? "关闭" : String(format: "%.1f秒", Double(lead) / 1000) }
    var nightName: String { ["自动（日出日落）", "白天", "夜间"][night] }
}

// ============================================================================
// 圆屏设置页（参考图3）
// ============================================================================
struct ScreenSettingsView: View {
    @ObservedObject private var s = ScreenSettings.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // 导航显示
                    VStack(alignment: .leading, spacing: 14) {
                        Text("导航显示").font(.title3.bold())
                        settingHeader("位置预判", desc: "按当前车速和方向提前预判圆屏地图的位置。秒数越大画面越早跟上移动，转弯时也可能预判过头。")
                        segmented(["关闭", "0.3秒", "0.6秒"], index: Binding(
                            get: { s.lead == 0 ? 0 : s.lead == 300 ? 1 : 2 },
                            set: { s.lead = [0, 300, 600][$0] }
                        ))

                        Divider()
                        settingHeader("风格", desc: s.styleName + " · " + ScreenSettings.styleDesc[s.style])
                        Menu {
                            ForEach(0..<4, id: \.self) { i in
                                Button {
                                    s.style = i
                                } label: {
                                    if s.style == i { Label(ScreenSettings.styleNames[i], systemImage: "checkmark") }
                                    else { Text(ScreenSettings.styleNames[i]) }
                                }
                            }
                        } label: {
                            HStack {
                                Text(s.styleName); Spacer()
                                Image(systemName: "chevron.up.chevron.down").foregroundColor(.accentColor)
                            }
                            .font(.body).padding(10).background(Color(.secondarySystemBackground)).cornerRadius(8)
                        }

                        Divider()
                        toggleRow("转向提示", desc: "高德提供路口图片时显示在圆屏上方（需路口图插件，并非每个转弯都有图）。", isOn: $s.turnHint)
                        toggleRow("HUD 模式", desc: "开启后圆屏隐藏小地图，只保留导航提示。", isOn: $s.hud)
                        toggleRow("调整视角高低", desc: "自动随车速调整；开启后可自行拉近或拉远。", isOn: $s.viewZoom)
                        toggleRow("清爽模式", desc: "隐藏电子眼等辅助提示，让导航画面更简洁。", isOn: $s.clean)

                        Divider()
                        settingHeader("夜间配色", desc: "自动按时段切换；早 6 点前、晚 7 点后使用夜间配色。")
                        segmented(["自动", "白天", "夜间"], index: Binding(
                            get: { s.night }, set: { s.night = $0 }
                        ))
                    }
                    .padding(16)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(14)
                }
                .padding()
            }
            .navigationTitle("圆屏设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func settingHeader(_ title: String, desc: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text(desc).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func toggleRow(_ title: String, desc: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center) {
            settingHeader(title, desc: desc)
            Spacer(minLength: 8)
            Toggle("", isOn: isOn).labelsHidden()
        }
    }

    private func segmented(_ labels: [String], index: Binding<Int>) -> some View {
        Picker("", selection: index) {
            ForEach(0..<labels.count, id: \.self) { Text(labels[$0]).tag($0) }
        }
        .pickerStyle(.segmented)
    }
}
