import SwiftUI

/// 服务 Key 设置（对齐最新 MotoNav：独立弹窗，高德 / 和风天气 分项保存）
///
/// Key 只保存在这台手机上。缺少高德 Key 时自动提示；和风天气可选。
struct KeySetupView: View {
    @ObservedObject var settings = Settings.shared
    @ObservedObject var weather = Weather.shared
    @Environment(\.dismiss) private var dismiss
    @State private var amapIn = Settings.shared.amapKey
    @State private var weatherHost = Weather.shared.host
    @State private var weatherKey = Weather.shared.key
    @State private var copied = false
    @State private var amapSaved = false
    @State private var weatherSaved = false
    @State private var weatherError = ""

    private var bundleID: String { Bundle.main.bundleIdentifier ?? "" }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("高德用于搜索、导航、普通底图和卫星图；和风天气用于圆屏天气。请使用自己的服务账号 Key，只保存在这台手机上。")
                        .font(.subheadline).foregroundColor(ContentView.sub)

                    // 高德 iOS Key 卡片
                    CardView {
                        HStack {
                            Text("高德 iOS Key").foregroundColor(AppTheme.text).bold()
                            Text("必填").font(.caption).foregroundColor(ContentView.pink)
                            Spacer()
                            Text(Settings.mask(settings.amapKeyInUse))
                                .font(.caption)
                                .foregroundColor(settings.amapKeyInUse.isEmpty ? Color.orange : ContentView.sub)
                        }
                        Text("不填的话搜索、导航、巡航都用不了").font(.caption).foregroundColor(ContentView.sub)
                        step(1, "打开高德开放平台，用手机号注册并完成实名认证")
                        step(2, "控制台 →「应用管理」→「我的应用」→「创建新应用」，再点「添加 Key」")
                        step(3, "服务平台选「iOS 平台」，安全码（Bundle ID）填下面这个：")
                        HStack {
                            Text(bundleID).font(.system(.callout, design: .monospaced)).foregroundColor(ContentView.cyan)
                                .textSelection(.enabled)
                            Spacer()
                            Button(copied ? "已复制" : "复制") {
                                UIPasteboard.general.string = bundleID
                                copied = true
                            }
                            .font(.subheadline.bold()).foregroundColor(ContentView.pink)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(ContentView.bg))
                        step(4, "把生成的 Key 复制，粘贴到下面")
                        keyField("粘贴高德 Key", text: $amapIn)
                        PillButton(title: "保存高德 Key", color: ContentView.pink) { saveAmap() }
                        Link(destination: URL(string: "https://console.amap.com/dev/key/app")!) {
                            Label("如何申请高德 Key", systemImage: "safari")
                                .font(.subheadline).foregroundColor(ContentView.cyan)
                        }
                        if amapSaved {
                            Text("高德 Key 已保存并生效").font(.caption).foregroundColor(.green)
                        }
                    }

                    // 和风天气卡片
                    CardView {
                        HStack {
                            Text("和风天气").foregroundColor(AppTheme.text).bold()
                            Spacer()
                            Text(weather.host.isEmpty || weather.key.isEmpty ? "未配置（可选）" : "已配置")
                                .font(.caption).foregroundColor(ContentView.sub)
                        }
                        Text("填写 API Host 和 API Key 后，可在圆屏查询当前天气和逐小时预报。")
                            .font(.caption).foregroundColor(ContentView.sub)
                        TextField("API Host：xxxx.qweatherapi.com", text: $weatherHost)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(ContentView.bg))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ContentView.stroke, lineWidth: 1))
                        SecureField("API Key", text: $weatherKey)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(ContentView.bg))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ContentView.stroke, lineWidth: 1))
                        PillButton(title: "保存天气配置", color: ContentView.cyan) { saveWeather() }
                        if !weatherError.isEmpty { Text(weatherError).font(.caption).foregroundColor(.orange) }
                        if weatherSaved {
                            Text("天气配置已保存").font(.caption).foregroundColor(.green)
                        }
                        Link(destination: URL(string: "https://developer.qweather.com/attribution.html")!) {
                            Label("查看配置指南", systemImage: "safari")
                                .font(.subheadline).foregroundColor(ContentView.cyan)
                        }
                    }

                    Button("以后再说") { dismiss() }
                        .font(.subheadline).foregroundColor(ContentView.sub)
                        .frame(maxWidth: .infinity)
                }
                .padding(16)
            }
            .background(ContentView.bg.ignoresSafeArea())
            .navigationTitle("服务 Key 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func step(_ n: Int, _ t: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").font(.caption.bold()).foregroundColor(.black)
                .frame(width: 18, height: 18).background(Circle().fill(ContentView.cyan))
            Text(t).font(.footnote).foregroundColor(AppTheme.text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func keyField(_ placeholder: String, text: Binding<String>) -> some View {
        HStack {
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .foregroundColor(AppTheme.text)
                .disableAutocorrection(true)
                .textInputAutocapitalization(.never)
            Button("粘贴") { if let s = UIPasteboard.general.string { text.wrappedValue = s.trimmingCharacters(in: .whitespacesAndNewlines) } }
                .font(.subheadline.bold()).foregroundColor(ContentView.cyan)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(ContentView.bg))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ContentView.stroke, lineWidth: 1))
    }

    private func saveAmap() {
        let old = settings.amapKeyInUse
        settings.amapKey = amapIn
        if settings.amapKeyInUse != old { settings.applyAmapKey() }   // 马上生效，不用重启
        amapSaved = true
    }

    private func saveWeather() {
        do {
            try weather.save(host: weatherHost, key: weatherKey.trimmingCharacters(in: .whitespacesAndNewlines))
            weatherError = ""
            weatherSaved = true
        } catch {
            weatherError = error.localizedDescription
        }
    }
}
