import SwiftUI

/// 高德 Key 设置页（导航必填门禁）。Key 只存在本机。
/// 申请：高德开放平台 → 创建应用 → 添加 Key → 服务平台选「iOS 平台」→ Bundle ID 填下面这串。
struct KeySetupView: View {
    @ObservedObject var router = RoutePlanner.shared
    @Environment(\.dismiss) private var dismiss
    @State private var keyIn = RoutePlanner.shared.amapKey
    @State private var copied = false

    private var bundleID: String { Bundle.main.bundleIdentifier ?? "com.motopeek.app" }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("导航必须填写高德 Key", systemImage: "key.fill")
                            .font(.headline).foregroundColor(.accentColor)
                        Text("填写后即可搜索目的地、规划带实时路况的路线、模拟骑车跑完全程，并在 App 内显示地图。Key 只保存在这台手机。")
                            .font(.subheadline).foregroundColor(.secondary)
                    }

                    GroupBox("怎么申请（个人实名认证后免费）") {
                        VStack(alignment: .leading, spacing: 10) {
                            step(1, "打开高德开放平台 console.amap.com，手机号注册并实名认证")
                            step(2, "应用管理 → 我的应用 → 创建新应用 → 添加 Key")
                            step(3, "服务平台选「iOS 平台」，安全码(Bundle ID)填下面这串：")
                            HStack {
                                Text(bundleID).font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled).foregroundColor(.accentColor)
                                Spacer()
                                Button(copied ? "已复制" : "复制") {
                                    UIPasteboard.general.string = bundleID; copied = true
                                }.font(.subheadline.bold())
                            }
                            .padding(10).background(Color(.secondarySystemBackground)).cornerRadius(8)
                            step(4, "生成 Key 后粘贴到下面，保存即可生效（不用重启）")
                        }
                        .padding(.vertical, 4)
                    }

                    GroupBox("粘贴 Key") {
                        HStack {
                            TextField("高德 iOS 平台 Key", text: $keyIn)
                                .textFieldStyle(.plain)
                                .disableAutocorrection(true)
                                .textInputAutocapitalization(.never)
                            Button("粘贴") {
                                if let s = UIPasteboard.general.string {
                                    keyIn = s.trimmingCharacters(in: .whitespacesAndNewlines)
                                }
                            }.font(.subheadline.bold())
                        }
                        Link("打开高德开放平台", destination: URL(string: "https://console.amap.com/dev/key/app")!)
                            .font(.subheadline)
                    }

                    Button {
                        router.amapKey = keyIn
                        router.applyKey()
                        dismiss()
                    } label: {
                        Text("保存并启用").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).disabled(keyIn.trimmingCharacters(in: .whitespaces).isEmpty)

                    Text("不填 Key 也能连接圆屏、看胎压、听音乐、刷天气；只有导航相关功能需要 Key。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                .padding()
            }
            .navigationTitle("高德 Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
    }

    private func step(_ n: Int, _ t: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").font(.caption.bold()).foregroundColor(.white)
                .frame(width: 18, height: 18).background(Circle().fill(Color.accentColor))
            Text(t).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }
}
