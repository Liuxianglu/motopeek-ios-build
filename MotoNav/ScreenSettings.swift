import SwiftUI

/// 圆屏设置分组。与最新 MotoNav 的「圆屏」页一致，按用途拆成若干可进入的子页。
enum ScreenSettingGroup: String, Identifiable, CaseIterable {
    case display, boot, music, gauge, connection
    var id: String { rawValue }
    var title: String {
        switch self {
        case .display: return "显示与地图"
        case .boot: return "开机设置"
        case .music: return "音乐控制"
        case .gauge: return "仪表与胎压"
        case .connection: return "连接管理"
        }
    }
    var subtitle: String {
        switch self {
        case .display: return "风格 · 亮度 · 夜间配色"
        case .boot: return "开机动画与提示音"
        case .music: return "封面 · 逐句歌词 · 媒体服务器"
        case .gauge: return "胎压监测与模拟报警"
        case .connection: return "配对 · 校时 · 忘记设备"
        }
    }
    var icon: String {
        switch self {
        case .display: return "circle.lefthalf.filled"
        case .boot: return "power"
        case .music: return "music.note"
        case .gauge: return "gauge.with.dots.needle.67percent"
        case .connection: return "antenna.radiowaves.left.and.right"
        }
    }
}

/// 圆屏设置分组入口列表（每行用 NavigationLink 推入子页，与 DeviceConnectionCard 一致）
struct ScreenSettingsList<Destination: View>: View {
    private let destination: (ScreenSettingGroup) -> Destination
    init(@ViewBuilder destination: @escaping (ScreenSettingGroup) -> Destination) {
        self.destination = destination
    }
    var body: some View {
        CardView {
            VStack(spacing: 0) {
                ForEach(Array(ScreenSettingGroup.allCases.enumerated()), id: \.element.id) { index, group in
                    NavigationLink { destination(group) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: group.icon)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(ContentView.cyan)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.title)
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundColor(AppTheme.text)
                                Text(group.subtitle)
                                    .font(.caption)
                                    .foregroundColor(AppTheme.sub)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(AppTheme.sub)
                        }
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if index < ScreenSettingGroup.allCases.count - 1 {
                        Divider().opacity(0.4)
                    }
                }
            }
        }
    }
}
