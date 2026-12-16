import SwiftUI

/// MotoPeek App 三页：导航 / 胎压 / 圆屏状态。
/// 音乐、天气由圆屏与 App 自动同步，不在 App 单独显示；轨迹规划并入导航页。
struct ContentView: View {
    @EnvironmentObject var ble: BleLink
    @StateObject private var sync = AutoSync.shared
    @StateObject private var router = RoutePlanner.shared
    @State private var tab = 0
    @State private var showLog = false
    @State private var showKeySetup = false
    @State private var showWeatherKey = false

    var body: some View {
        NavigationStack {
            TabView(selection: $tab) {
                navTab.tag(0)
                    .tabItem { Label("导航", systemImage: "location.fill") }
                tpmsTab.tag(1)
                    .tabItem { Label("胎压", systemImage: "tire") }
                screenTab.tag(2)
                    .tabItem { Label("圆屏状态", systemImage: "circle.circle") }
            }
            .navigationTitle(tab == 0 ? "导航" : tab == 1 ? "胎压" : "圆屏状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 6) {
                        Circle().fill(ble.connected ? .green : .orange).frame(width: 9, height: 9)
                        Button { ble.syncClock() } label: { Image(systemName: "clock.arrow.circlepath") }
                    }
                }
            }
        }
        // 天气 KEY -sheet 必须挂在整个页面最外层：按钮在「圆屏状态」Tab，
        // 若把 sheet 挂在导航 Tab 上，TabView 只渲染当前 Tab 时该修饰符不在层级里，点击无反应。
        .sheet(isPresented: $showWeatherKey) { WeatherKeyView() }
        .onAppear { sync.start() }
        .onOpenURL { url in
            guard url.scheme == "motopeek", url.host == "track",
                  let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
            let q = c.queryItems ?? []
            let t = q.first { $0.name == "title" }?.value ?? ""
            let a = q.first { $0.name == "artist" }?.value ?? "--"
            sync.applySharedTrack(title: t, artist: a)
        }
    }

    // MARK: - 导航页（高德 Key 门禁 + 内嵌地图 + 搜索 + 方案 + 模拟/真实导航）
    private var navTab: some View {
        Form {
            // Key 门禁：没填 Key 时搜索/导航都不能用
            Section {
                if router.keyReady {
                    HStack {
                        Image(systemName: "key.fill").foregroundColor(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("高德 Key 已启用").font(.subheadline)
                            Text("地图 / 搜索 / 实时路况 / 模拟导航可用").font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("更换") { showKeySetup = true }.buttonStyle(.plain)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                            Text("导航需要高德 Key").font(.subheadline.bold())
                        }
                        Text("搜索、地图、路线规划和模拟导航都必须先填 Key（个人实名认证后免费）。")
                            .font(.caption).foregroundColor(.secondary)
                        Button("去设置高德 Key") { showKeySetup = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }

            // App 内嵌高德地图：显示位置 / 路线 / 目的地
            if router.keyReady {
                Section("地图") {
                    AmapMapView(router: router)
                        .frame(height: 260)
                        .cornerRadius(10)
                    if router.simulating || router.navigating {
                        HStack {
                            Image(systemName: "location.fill").foregroundColor(.pink)
                            Text(router.simulating ? "模拟导航中" : "导航中").font(.subheadline)
                            Spacer()
                            Text(router.remainText).font(.subheadline.bold()).foregroundColor(.pink)
                        }
                    }
                }
            }

            Section {
                VStack(spacing: 10) {
                    HStack {
                        Image(systemName: "bicycle.circle.fill").foregroundColor(.accentColor)
                        Text("巡航模式").font(.headline)
                        Spacer()
                    }
                    Text("不设目的地，也能查看地图和车速").font(.caption).foregroundColor(.secondary)
                    Button {
                        if router.cruising { router.stopCruise() } else { router.startCruise() }
                    } label: {
                        Text(router.cruising ? "结束巡航" : "开始巡航").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.vertical, 4)
            }

            Section {
                Picker("路线类型", selection: $router.motorcycle) {
                    Text("摩托车（不走高速）").tag(true)
                    Text("驾车").tag(false)
                }
                .pickerStyle(.segmented)
            }

            Section("去哪儿") {
                HStack {
                    TextField("搜索地点、地址", text: $router.query)
                        .submitLabel(.search)
                        .onSubmit { router.search(router.query) }
                    Button("搜索") { router.search(router.query) }
                        .buttonStyle(.borderedProminent)
                }
                if !router.hits.isEmpty {
                    ForEach(router.hits) { h in
                        HStack {
                            Button { router.plan(h) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(h.name)
                                    Text(h.address).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            Button { router.addWaypoint(h) } label: {
                                Image(systemName: "plus.circle")
                            }.buttonStyle(.borderless)
                        }
                    }
                }
            }

            // 路线方案选择（搜索目的地后）
            if !router.routeOptions.isEmpty {
                Section("选择路线方案") {
                    Text(router.status).font(.subheadline).foregroundColor(.secondary)
                    ForEach(router.routeOptions.indices, id: \.self) { i in
                        let opt = router.routeOptions[i]
                        Button {
                            router.selectRoute(i)
                        } label: {
                            HStack {
                                Image(systemName: router.selectedRouteIndex == i ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(router.selectedRouteIndex == i ? .accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(opt.label) · \(opt.minutes) 分钟")
                                    Text(opt.distanceText).font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Picker("模拟速度", selection: $router.simSpeed) {
                        Text("60 km/h").tag(60)
                        Text("100 km/h").tag(100)
                        Text("120 km/h").tag(120)
                    }.pickerStyle(.segmented)
                    HStack(spacing: 12) {
                        Button {
                            router.startSimulation()
                        } label: {
                            Text("模拟导航").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent)
                        Button {
                            router.startRealNavigation()
                        } label: {
                            Text("开始导航").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent)
                    }
                    if router.simulating || router.navigating {
                        Button("结束导航") { router.end() }.foregroundColor(.red)
                    }
                    Text("模拟导航沿高德真实路线以选定速度跑完全程，圆屏同步显示。")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }

            if !router.waypoints.isEmpty {
                Section("途经点（最多三个）") {
                    ForEach(router.waypoints, id: \.id) { w in
                        Text(w.name).font(.subheadline)
                    }
                    Button("清空途经点") { router.clearWaypoints() }
                }
            }

            if !router.recent.isEmpty {
                Section("最近去过") {
                    ForEach(router.recent, id: \.self) { name in
                        Button { router.query = name; router.search(name) } label: {
                            HStack {
                                Image(systemName: "clock.arrow.circlepath").foregroundColor(.secondary)
                                Text(name)
                                Spacer()
                            }
                        }
                    }
                }
            }

            if !router.steps.isEmpty {
                Section("路线信息") {
                    ForEach(router.steps, id: \.self) { Text($0).font(.caption) }
                }
            }

            Section {
                Text(router.status).font(.footnote).foregroundColor(.secondary)
            }
        }
        .sheet(isPresented: $showKeySetup) { KeySetupView() }
    }

    // MARK: - 胎压页（自动监测 + 调试）
    private var tpmsTab: some View {
        Form {
            if sync.tpmsAlert {
                Section {
                    Label("圆屏报告胎压危险报警", systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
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
                Button("恢复正常") { ble.send("#TP,240,0,235,0") }
                    .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 圆屏状态页（连接 + 音乐/天气同步状态 + 设置）
    private var screenTab: some View {
        Form {
            Section("连接") {
                Label(ble.status, systemImage: "bluetooth")
                Text(ble.connected ? "手机已连接小圆屏" : "手机未连接").font(.footnote)
                    .foregroundColor(ble.connected ? .green : .secondary)
            }
            Section("音乐 · 零操作同步") {
                Label(sync.musicStatus, systemImage: "music.note")
                Text(sync.sourceNote).font(.footnote).foregroundColor(.secondary)
                Text("圆屏经蓝牙 AMS 直读 iPhone 正在播放（网易云 / QQ 音乐等），歌名、歌手、封面、歌词自动同步，App 不显示音乐界面。")
                    .font(.footnote).foregroundColor(.secondary)
                Button("重新拉取歌曲信息") { ble.send("#AMS?") }
                    .buttonStyle(.plain)
            }
            Section("天气 · MotoNav 同款（需和风 KEY）") {
                Label(sync.weatherStatus, systemImage: "cloud.sun")
                Text("圆屏天气页为黑色矢量风格，数据来自和风天气，按手机定位取实况+逐小时预报。")
                    .font(.footnote).foregroundColor(.secondary)
                Button(QWeather.shared.configured ? "配置天气 KEY（已配置）" : "配置天气 KEY（必填）") { showWeatherKey = true }
                    .buttonStyle(.plain)
                Button("立即刷新天气") { sync.fetchWeather() }
                    .buttonStyle(.plain)
            }
            Section("调试") {
                Toggle("通信日志", isOn: $showLog)
                if showLog {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(ble.log, id: \.self) { Text($0).font(.system(size: 10, design: .monospaced)) }
                        }
                    }.frame(maxHeight: 160)
                }
            }
            Section("配对说明") {
                Text("首次使用：在 iPhone 设置 → 蓝牙忽略本设备，重启圆屏，在开机 2 分钟内点击系统配对请求，输入圆屏显示的 6 位配对码。配对后即可零操作同步网易云。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
    }
}
