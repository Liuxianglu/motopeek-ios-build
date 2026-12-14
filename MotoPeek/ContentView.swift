import SwiftUI

/// MotoPeek App 三页：导航 / 胎压 / 圆屏状态。
/// 音乐、天气由圆屏与 App 自动同步，不在 App 单独显示；轨迹规划并入导航页。
struct ContentView: View {
    @EnvironmentObject var ble: BleLink
    @StateObject private var sync = AutoSync.shared
    @StateObject private var router = RoutePlanner.shared
    @State private var tab = 0
    @State private var showLog = false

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

    // MARK: - 导航页（巡航 + 摩托/自行车 + 搜索 + 途经点 + 历史 + 路线步骤）
    private var navTab: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    HStack {
                        Image(systemName: "car.fill").foregroundColor(.accentColor)
                        Text("巡航模式").font(.headline)
                        Spacer()
                    }
                    Text("不设目的地，也能查看地图和道路提醒").font(.caption).foregroundColor(.secondary)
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
                    Text("摩托车").tag(true)
                    Text("自行车").tag(false)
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
                Button {
                    UIPasteboard.general.string.map { router.pasteAmapRoute($0) }
                } label: {
                    Label("粘贴高德分享的路线", systemImage: "doc.on.clipboard")
                        .font(.subheadline).foregroundColor(.orange)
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
                Section {
                    HStack {
                        Text("路线历史").font(.headline)
                        Spacer()
                        Button("高德登录 / 验证") { }.font(.caption)
                    }
                    Text(router.status).font(.subheadline).foregroundColor(.secondary)
                    ForEach(router.routeOptions.indices, id: \.self) { i in
                        let opt = router.routeOptions[i]
                        Button {
                            router.selectedRouteIndex = i
                        } label: {
                            HStack {
                                Image(systemName: router.selectedRouteIndex == i ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(router.selectedRouteIndex == i ? .accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("方案 \(opt.index) · \(opt.minutes) 分钟")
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
                            Text(router.simulating ? "重新模拟" : "模拟导航").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent)
                        Button {
                            router.startRealNavigation()
                        } label: {
                            Text("开始导航").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent)
                    }
                    if router.simulating {
                        Button("停止模拟") { router.stopSimulation(); router.status = "模拟已停止" }
                            .foregroundColor(.red)
                    }
                    Text("账号过期时，可在这里重新登录高德验证。可提前准备沿线地图：罪恶都市和极简黑白支持在「圆屏设置」中开启锁屏联网补图。")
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
                Section("最近去过 / 路线历史") {
                    ForEach(router.recent, id: \.self) { name in
                        Button {
                            router.search(name)
                        } label: {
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
                Section("路线步骤（已下发圆屏）") {
                    ForEach(router.steps, id: \.self) { Text($0).font(.caption) }
                    Button("结束导航", role: .destructive) { router.end() }
                }
            }

            Section {
                TextField("高德 Key（可选，留空用系统地图）", text: $router.amapKey).font(.caption)
                Text(router.status).font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    // MARK: - 胎压页（自动监测 + 调试）
    private var tpmsTab: some View {
        Form {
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
                    .foregroundColor(.red)
                Button("恢复正常") { ble.send("#TP,240,0,235,0") }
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
            }
            Section("天气 · 自动同步") {
                Label(sync.weatherStatus, systemImage: "cloud.sun")
                Text("按手机定位取实时天气，圆屏显示动态背景，App 不单独显示天气页。")
                    .font(.footnote).foregroundColor(.secondary)
                Button("立即刷新天气") { sync.fetchWeather() }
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
