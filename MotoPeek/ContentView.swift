import SwiftUI
import UIKit

/// MotoPeek App 四页：导航 / 胎压 / 圆屏 / 设置（参考 MotoNav 布局，改为我们自己的功能）。
/// 音乐、天气由圆屏与 App 自动同步，不在 App 单独显示；轨迹规划并入导航页。
/// 高德 KEY / 天气 KEY 统一放到「设置 → 通用」。
struct ContentView: View {
    @EnvironmentObject var ble: BleLink
    @StateObject private var sync = AutoSync.shared
    @StateObject private var router = RoutePlanner.shared
    @ObservedObject private var settings = ScreenSettings.shared
    @ObservedObject private var wx = QWeather.shared
    @State private var tab = 0
    @State private var showKeySetup = false
    @State private var showWeatherKey = false
    @State private var showScreenSettings = false
    @State private var showShareImport = false
    @State private var shareText = ""

    private let titles = ["导航", "胎压", "圆屏", "设置"]
    private let icons = ["location.fill", "tire", "circle.circle", "gearshape"]

    var body: some View {
        NavigationStack {
            TabView(selection: $tab) {
                navTab.tag(0).tabItem { Label("导航", systemImage: "location.fill") }
                tpmsTab.tag(1).tabItem { Label("胎压", systemImage: "tire") }
                screenTab.tag(2).tabItem { Label("圆屏", systemImage: "circle.circle") }
                settingsTab.tag(3).tabItem { Label("设置", systemImage: "gearshape") }
            }
            .navigationTitle(titles[tab])
            .navigationBarTitleDisplayMode(.inline)
        }
        // sheet 必须挂在整个页面最外层，否则 TabView 只渲染当前页时修饰符不在层级里，点击无反应
        .sheet(isPresented: $showWeatherKey) { WeatherKeyView() }
        .sheet(isPresented: $showKeySetup) { KeySetupView() }
        .sheet(isPresented: $showScreenSettings) { ScreenSettingsView() }
        .sheet(isPresented: $showShareImport) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 14) {
                    Text("把高德 App 里规划好的路线「分享 → 复制链接」，粘到下面。支持驾车、摩托车、骑行路线。")
                        .font(.subheadline).foregroundColor(.secondary)
                    TextEditor(text: $shareText)
                        .frame(minHeight: 100)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.3)))
                    Button {
                        if let s = UIPasteboard.general.string, !s.isEmpty { shareText = s }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                            .font(.subheadline)
                    }.buttonStyle(.bordered)
                    Button {
                        let t = shareText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !t.isEmpty else { return }
                        showShareImport = false
                        shareText = ""
                        router.importShare(t, autoStart: true)
                    } label: {
                        Text("导入并直接导航").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).disabled(shareText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                }.padding()
                .navigationTitle("导入分享路线")
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("取消") { showShareImport = false } } }
            }
        }
        // 分享路线导入结果：成功/失败都明确反馈，不再"点了没反应"
        .alert("导入分享路线", isPresented: $router.showShareNotice) {
            Button("好", role: .cancel) { }
        } message: {
            Text(router.shareNotice)
        }
        // 点「开始导航 / 模拟导航」跳到与 MotoNav 一致的导航界面
        .fullScreenCover(isPresented: $router.showNaviScreen) { PeekNaviScreen() }
        .onAppear {
            sync.start()
            settings.pushAll()          // 连接后用当前设置补齐固件
            // 一致性守卫：导航页显示着但已不在导航（单例残留/异常退出），强制回主页，
            // 避免"没点导航却停在全屏导航页"。
            if router.showNaviScreen && !router.navigating {
                router.showNaviScreen = false
                router.showArrived = false
            }
            // v1.0.28：从高德复制链接后打开 App，系统会自动弹「想从高德地图粘贴」；
            // 用户点允许后读到的就是路线链接，直接导入并开始导航，无需再点任何按钮。
            // 延迟一点等剪贴板权限提示与 UI 稳定。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                _ = router.pasteAndGoFromClipboard()
            }
        }
        .onChange(of: ble.connected) { connected in
            if connected { settings.pushAll() }
        }
        .onOpenURL { url in
            if url.scheme == "motopeek", url.host == "track",
               let c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let q = c.queryItems ?? []
                let t = q.first { $0.name == "title" }?.value ?? ""
                let a = q.first { $0.name == "artist" }?.value ?? "--"
                sync.applySharedTrack(title: t, artist: a)
                return
            }
            // 高德 App 分享的路线链接：跳到导航页并导入
            let s = url.absoluteString
            if AmapShare.looksLikeShare(s) {
                tab = 0
                router.importShare(s)
            }
        }
    }

    // MARK: - 旧导航页保留作数据兜底参考（界面已按 MotoNav 官方流程重做）
    private var navTabLegacy: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 顶部标识
                HStack(alignment: .firstTextBaseline) {
                    Text("MotoPeek").font(.largeTitle.bold())
                    Spacer()
                    Text("圆屏导航").font(.caption).foregroundColor(.secondary)
                }

                // 巡航模式卡片
                VStack(alignment: .leading, spacing: 10) {
                    Text("巡航模式").font(.headline)
                    Text("不设目的地，也能查看当前位置和真实路况").font(.caption).foregroundColor(.secondary)
                    Button {
                        if router.cruising { router.stopCruise() } else { router.startCruise() }
                    } label: {
                        Text(router.cruising ? "结束巡航" : "开始巡航").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .card()

                // 路线类型：摩托车 / 自行车
                HStack(spacing: 10) {
                    Button {
                        router.motorcycle = true
                    } label: {
                        Text("摩托车路线规划")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(router.motorcycle ? Color.accentColor.opacity(0.18) : Color(.secondarySystemBackground))
                            .foregroundColor(router.motorcycle ? .accentColor : .primary)
                            .cornerRadius(20)
                    }
                    Button {
                        router.motorcycle = false
                    } label: {
                        Text("自行车路线规划")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(!router.motorcycle ? Color.accentColor.opacity(0.18) : Color(.secondarySystemBackground))
                            .foregroundColor(!router.motorcycle ? .accentColor : .primary)
                            .cornerRadius(20)
                    }
                }
                .buttonStyle(.plain)

                // 去哪儿
                VStack(alignment: .leading, spacing: 10) {
                    Text("去哪儿").font(.headline)
                    HStack {
                        TextField("搜索地点、地址", text: $router.query)
                            .submitLabel(.search)
                            .onSubmit { router.search(router.query) }
                            .textFieldStyle(.roundedBorder)
                        Button("搜索") { router.search(router.query) }.buttonStyle(.borderedProminent)
                    }
                    if !router.hits.isEmpty {
                        ForEach(router.hits.prefix(6)) { h in
                            HStack {
                                Button { router.plan(h) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(h.name).font(.subheadline)
                                        Text(h.address).font(.caption).foregroundColor(.secondary)
                                    }
                                }
                                Button { router.addWaypoint(h) } label: {
                                    Image(systemName: "plus.circle")
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                    if !router.destinationName.isEmpty {
                        Divider()
                        HStack {
                            Text("目的地：\(router.destinationName)").font(.subheadline)
                            Spacer()
                            Button("换目的地") { router.query = ""; router.hits = [] }.font(.caption)
                        }
                        if !router.waypoints.isEmpty {
                            Button("清空途经点（\(router.waypoints.count)）") { router.clearWaypoints() }.font(.caption)
                        }
                    }
                    // 速度档位
                    Text("模拟速度").font(.caption).foregroundColor(.secondary)
                    Picker("模拟速度", selection: $router.simSpeed) {
                        Text("60 km/h").tag(60); Text("100 km/h").tag(100); Text("120 km/h").tag(120)
                    }.pickerStyle(.segmented)
                    // 不走高速（独立于车型；摩托/自行车默认也不上高速）
                    Toggle("不走高速", isOn: $router.avoidHighway)
                }
                .card()

                // 方案 + 开始导航
                if !router.routeOptions.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("选择路线方案").font(.headline)
                        Text(router.status).font(.caption).foregroundColor(.secondary)
                        ForEach(router.routeOptions.indices, id: \.self) { i in
                            let opt = router.routeOptions[i]
                            Button { router.selectRoute(i) } label: {
                                HStack {
                                    Image(systemName: router.selectedRouteIndex == i ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor(router.selectedRouteIndex == i ? .accentColor : .secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(opt.label) · \(opt.minutes) 分钟")
                                        Text(opt.distanceText).font(.caption).foregroundColor(.secondary)
                                    }
                                }
                            }.buttonStyle(.plain)
                        }
                        HStack(spacing: 12) {
                            Button { router.startSimulation() } label: {
                                Text("模拟导航").frame(maxWidth: .infinity)
                            }.buttonStyle(.borderedProminent)
                            Button { router.startRealNavigation() } label: {
                                Text("开始导航").frame(maxWidth: .infinity)
                            }.buttonStyle(.borderedProminent)
                        }
                        if router.simulating || router.navigating {
                            Button("结束导航") { router.end() }.foregroundColor(.red)
                        }
                    }
                    .card()
                }

                // 内嵌地图
                if router.keyReady {
                    AmapMapView(router: router)
                        .frame(height: 260).cornerRadius(12)
                    if router.simulating || router.navigating {
                        HStack {
                            Image(systemName: "location.fill").foregroundColor(.pink)
                            Text(router.simulating ? "模拟导航中" : "导航中").font(.subheadline)
                            Spacer()
                            Text(router.remainText).font(.subheadline.bold()).foregroundColor(.pink)
                        }
                    }
                }

                if !router.recent.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("最近去过").font(.headline)
                        ForEach(router.recent, id: \.self) { name in
                            Button { router.query = name; router.search(name) } label: {
                                HStack {
                                    Image(systemName: "clock.arrow.circlepath").foregroundColor(.secondary)
                                    Text(name); Spacer()
                                }
                            }.buttonStyle(.plain)
                        }
                    }.card()
                }

                Text(router.status).font(.footnote).foregroundColor(.secondary)
            }
            .padding()
        }
    }

    // MARK: - 导航页（按 MotoNav 官方流程：搜索 → 选路 → 导航中回到导航）
    private var navTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text("MotoPeek").font(.largeTitle.bold())
                    Spacer()
                    Text(ble.connected ? "圆屏已连接" : "正在连接圆屏…")
                        .font(.caption).foregroundColor(ble.connected ? .green : .orange)
                }

                // v1.0.28：巡航模式放最上面（官方 MotoNav 布局）
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("巡航模式").font(.headline)
                        Spacer()
                        if router.cruising { Text("进行中").font(.caption).foregroundColor(.cyan) }
                    }
                    Text("不设目的地，也能查看地图与实时路况").font(.caption).foregroundColor(.secondary)
                    Button {
                        if router.cruising { router.stopCruise() } else { router.startCruise() }
                    } label: {
                        Text(router.cruising ? "结束巡航" : "开始巡航").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                }
                .card()

                // v1.0.28：去掉「去哪儿」搜索框（那是汽车导航路径）。
                // 主入口改为「粘贴高德路线开始导航」——复制高德链接后打开本 App，
                // 系统弹「想从高德地图粘贴」，允许后直接导入并开始导航。
                VStack(alignment: .leading, spacing: 10) {
                    Text("粘贴高德路线，直接开始导航").font(.headline)
                    Text("在高德 App 规划好路线 → 分享 → 复制链接；回到本 App 会自动弹粘贴确认，允许后即刻导航。")
                        .font(.caption).foregroundColor(.secondary)
                    Button {
                        if !router.pasteAndGoFromClipboard() { showShareImport = true }
                    } label: {
                        Label("从剪贴板粘贴并导航", systemImage: "doc.on.clipboard.fill")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                    Button { showShareImport = true } label: {
                        Label("手动粘贴链接（打开输入页）", systemImage: "square.and.arrow.down")
                            .font(.subheadline)
                    }
                    if !router.destinationName.isEmpty {
                        Divider()
                        HStack {
                            Label(router.destinationName, systemImage: "mappin.circle.fill").foregroundColor(.cyan)
                            Spacer()
                            Button("清除") { router.end() }.font(.caption)
                        }
                    }
                }
                .card()

                // 路线参数：车型、模拟速度（粘贴导入后生效）
                VStack(alignment: .leading, spacing: 10) {
                    Text("路线设置").font(.headline)
                    Picker("出行方式", selection: $router.motorcycle) {
                        Text("摩托车").tag(true)
                        Text("自行车 / 驾车").tag(false)
                    }.pickerStyle(.segmented)
                    Text("模拟速度").font(.caption).foregroundColor(.secondary)
                    Picker("模拟速度", selection: $router.simSpeed) {
                        Text("60 km/h").tag(60); Text("100 km/h").tag(100); Text("120 km/h").tag(120)
                    }.pickerStyle(.segmented)
                    Toggle("不走高速", isOn: $router.avoidHighway)
                }
                .card()

                // 导航进行中：官方「回到导航」入口（HUD 收起后导航仍在跑）
                if router.navigating || router.simulating {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("导航继续运行中", systemImage: "location.north.line").bold().foregroundColor(.cyan)
                        HStack {
                            Text(router.remainText.isEmpty ? "沿路线前进" : router.remainText)
                                .font(.caption).foregroundColor(.secondary)
                            Spacer()
                            Button("回到导航") { router.showNaviScreen = true }
                                .buttonStyle(.borderedProminent)
                        }
                        Button("结束导航") { router.end() }.foregroundColor(.red).font(.caption)
                    }
                    .card()
                }

                // 路线方案 + 开始导航
                if !router.routeOptions.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("选择路线方案").font(.headline)
                        Text(router.status).font(.caption).foregroundColor(.secondary)
                        ForEach(router.routeOptions.indices, id: \.self) { i in
                            let opt = router.routeOptions[i]
                            Button { router.selectRoute(i) } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: router.selectedRouteIndex == i ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor(router.selectedRouteIndex == i ? .cyan : .secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(opt.label).font(.subheadline.weight(.semibold))
                                        Text(opt.detailText).font(.caption).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                }
                            }.buttonStyle(.plain)
                        }
                        HStack(spacing: 12) {
                            Button { router.startSimulation() } label: {
                                Text("模拟导航").frame(maxWidth: .infinity)
                            }.buttonStyle(.borderedProminent)
                            Button { router.startRealNavigation() } label: {
                                Text("开始导航").frame(maxWidth: .infinity)
                            }.buttonStyle(.borderedProminent)
                        }
                    }
                    .card()
                }

                // 路线预览（官方地图优先的统一界面）
                if router.keyReady {
                    AmapMapView(router: router)
                        .frame(height: 280).cornerRadius(12)
                }

                if !router.recent.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("最近去过").font(.headline)
                        ForEach(router.recent.prefix(8), id: \.self) { name in
                            Button {
                                router.query = name; router.search(name)
                            } label: {
                                HStack {
                                    Image(systemName: "clock.arrow.circlepath").foregroundColor(.secondary)
                                    Text(name); Spacer()
                                }
                            }.buttonStyle(.plain)
                        }
                    }.card()
                }

                Text(router.status).font(.footnote).foregroundColor(.secondary)
            }
            .padding()
        }
    }

    // MARK: - 胎压页
    private var tpmsTab: some View {
        Form {
            if sync.tpmsAlert {
                Section {
                    Label("圆屏报告胎压危险报警", systemImage: "exclamationmark.triangle.fill").foregroundColor(.red)
                    Button("确认并清除提示") { sync.tpmsAlert = false }.buttonStyle(.plain)
                }
            }
            Section("连接状态") {
                Label("圆屏自行扫描 BLE 广播型胎压传感器", systemImage: "tire")
                Text("圆屏胎压卡片下方显示「胎压传感器已连接 / 等待胎压传感器」与「手机已连接小圆屏 / 手机未连接」。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section("报警逻辑") {
                Text("危险持续 3 秒（连续 6 次采样），无论当前在哪一页都会自动跳到胎压页并鸣叫；点屏幕或按 BOOT 键静音。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section("调试（验证用）") {
                Button("模拟危险报警（验证自动跳转）") { ble.send("#TP,155,2,235,0") }
                    .foregroundColor(.red).buttonStyle(.plain)
                Button("恢复正常（退出模拟/回到实况）") { ble.send("#TPR") }.buttonStyle(.plain)
            }
        }
    }

    // MARK: - 圆屏页（设备卡片 + 连接管理 + 圆屏设置入口）
    private var screenTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("圆屏").font(.largeTitle.bold())

                // 设备卡片
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("导航屏").font(.subheadline).foregroundColor(.secondary)
                            Text("MotoPeek-AD82").font(.title2.bold())
                            Text("圆屏导航").font(.subheadline).foregroundColor(.secondary)
                        }
                        Spacer()
                        // 圆屏缩略示意
                        ZStack {
                            Circle().fill(Color.black).frame(width: 96, height: 96)
                            Circle().stroke(Color.gray.opacity(0.5), lineWidth: 4).frame(width: 96, height: 96)
                            VStack {
                                Text("200 m").font(.caption.bold()).foregroundColor(.white)
                                Text("28").font(.title3.bold()).foregroundColor(.white)
                            }
                        }
                    }
                    HStack(spacing: 6) {
                        Circle().fill(ble.connected ? .green : .orange).frame(width: 8, height: 8)
                        Text(ble.connected ? "圆屏已连接" : "正在连接圆屏…").font(.subheadline)
                    }
                    Text("设备电量：\(ble.connected ? "正常" : "--")").font(.caption).foregroundColor(.secondary)
                    HStack {
                        Button {
                            // 触发一次扫描/连接（BLE 自动重连，这里补发设置与时间同步）
                            settings.pushAll(); ble.syncClock()
                        } label: {
                            Label("连接", systemImage: "bolt.fill").font(.subheadline.bold())
                        }.buttonStyle(.borderedProminent)
                        Spacer()
                    }
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(settings.styleName).font(.subheadline.bold())
                            Text(mapStatus).font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    Divider()
                    Button {
                        showScreenSettings = true
                    } label: {
                        HStack {
                            Image(systemName: "gearshape")
                            Text("圆屏设置")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                    }.buttonStyle(.plain).foregroundColor(.accentColor)
                }
                .card()

                // 连接管理
                VStack(alignment: .leading, spacing: 12) {
                    Text("连接管理").font(.headline)
                    Text(ble.status).font(.subheadline).foregroundColor(.secondary)
                    Button {
                        // 换一块圆屏：断开当前，重新扫描（固件配对窗口需重启圆屏）
                        ble.send("#UNPAIR")
                    } label: {
                        HStack { Image(systemName: "arrow.triangle.2.circlepath"); Text("换一块圆屏") }
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                    Text("更换圆屏时按设备名称选择，并按圆屏提示完成配对。")
                        .font(.caption).foregroundColor(.secondary)
                    HStack(spacing: 10) {
                        Button { sync.repullCurrentTrack() } label: {
                            HStack(spacing: 4) { Image(systemName: "arrow.clockwise"); Text("重新拉取歌曲信息") }
                        }.buttonStyle(.plain)
                    }
                    Text("换顺序开机后专辑不显示时点此重推，无需重启 App。")
                        .font(.caption).foregroundColor(.secondary)
                }
                .card()
            }
            .padding()
        }
    }

    // MARK: - 设置页（通用：高德 KEY + 天气 KEY）
    private var settingsTab: some View {
        Form {
            Section("通用") {
                // 高德 KEY
                HStack {
                    Image(systemName: "key.fill").foregroundColor(router.keyReady ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("高德 KEY").font(.subheadline)
                        Text(router.keyReady ? "已启用 · 地图/搜索/导航可用" : "未配置 · 导航功能不可用")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("设置") { showKeySetup = true }.buttonStyle(.borderless)
                }
                // 天气 KEY
                HStack {
                    Image(systemName: "cloud.sun.fill").foregroundColor(wx.configured ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("天气 KEY").font(.subheadline)
                        Text(wx.configured ? "已配置 · 和风天气" : "未配置 · 天气页不可用")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("设置") { showWeatherKey = true }.buttonStyle(.borderless)
                }
                if wx.configured {
                    Button("立即刷新天气") { wx.request(force: true) }.buttonStyle(.plain)
                }
            }
            Section("关于") {
                Text("MotoPeek · 圆屏导航副屏").font(.subheadline)
                Text("固件版本与手机连接后可在圆屏「关于」中查看。").font(.caption).foregroundColor(.secondary)
            }
        }
    }

    private var mapStatus: String {
        if !router.keyReady { return "底图：请先配置高德 KEY" }
        if router.navigating || router.simulating { return "底图：实时路况导航中" }
        if router.cruising { return "底图：巡航中 · 真实路况" }
        return "底图：导航/巡航时自动下载真实地图"
    }
}

// 卡片背景修饰
private extension View {
    func card() -> some View {
        self.padding(16)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(14)
    }
}
