import Foundation
import CoreBluetooth
import UIKit

/// 版本：跟随 App 版本（见 Config.swift 的 APP_VERSION）
///
/// 和圆屏的蓝牙连接（低功耗蓝牙）。协议和安卓版完全一样：
/// - 收件箱 RX：手机写文字指令（"R,120"、"#v,42"…）、文字图片（'B' 开头的二进制包）、
///   小地图大块数据（'M' 开头，iOS v0.2 起：地图块、路线，导航消息优先，空闲时再发）
/// - 发件箱 TX：圆屏通知手机（"T,W" 要天气、"S,…" 帧率统计、"K,类型,编号" 大块数据收齐…）
/// - 同一类状态消息在队列里只留最新一条；连上后把所有状态补发一遍
final class BleLink: NSObject, ObservableObject {
    static let shared = BleLink()

    private let serviceUUID = CBUUID(string: "6e400001-b5a3-f393-e0a9-e50e24dcca9e")
    private let rxUUID = CBUUID(string: "6e400002-b5a3-f393-e0a9-e50e24dcca9e")
    private let txUUID = CBUUID(string: "6e400003-b5a3-f393-e0a9-e50e24dcca9e")
    private let MAX_WRITE = 500
    private let IMG_HEADER = 10
    private let BULK_HEADER = 15

    @Published var status = "未连接"
    struct ScreenChoice:Identifiable { let id:UUID;let name:String }
    @Published private(set) var screenName=""
    @Published private(set) var screenBattery:Int?
    @Published private(set) var screenCharging=false
    @Published private(set) var availableScreens:[ScreenChoice]=[]
    private var screenChoices:[UUID:CBPeripheral]=[:]
    private var choosingScreen=false
    @Published private(set) var mediaLyricsSupported = false
    @Published private(set) var mediaLyricsActive = false
    @Published private(set) var mediaAMSControls = 0
    @Published var mediaLyricsStatus = ""
    @Published var mediaSongInfo = ""
    @Published private(set) var mediaHIDSupported = false
    @Published private(set) var mediaHIDReady = false
    @Published private(set) var mediaHIDMode = false
    @Published private(set) var verified = false
    private var buildingProbe = BleCapabilityProbe()
    private var buildingQueries: Int { buildingProbe.attempts }
    private var txNotifyReady = false
    @Published private(set) var buildingsSupported = false
    @Published var isReady = false
    @Published var sentCount = 0
    @Published var lastSent = ""
    @Published var screenStats = ""
    // iOS v0.6 圆屏每 2 秒回报的 "S,帧率,画一帧,推屏,屏幕MHz,画地图,画边框,快速刷屏,底图,核心数"（只在显示小地图时才发）
    @Published var screenFps = ""
    @Published var screenMHz = -1                   // -1 = 还不知道
    @Published var screenFast = -1
    @Published var statAt = Date.distantPast

    // 胎压：圆屏独立扫描 BLE 广播传感器；App 发起扫描 → 固件上报候选 → 用户手动指定轮位绑定
    @Published var tpFront = 0.0
    @Published var tpRear = 0.0
    @Published var tpFrontTemp = -99
    @Published var tpRearTemp = -99
    @Published var tpFrontAlarm = 3            // 0 正常 1 偏低 2 危险 3 未连接/未绑定
    @Published var tpRearAlarm = 3
    @Published var tpMacFront = ""             // 已绑定 MAC（空 = 未绑定）
    @Published var tpMacRear = ""
    @Published var tpVidFront = ""             // 已绑定厂商编号（稳定字节 hex；空 = 未按编号绑定）
    @Published var tpVidRear = ""
    @Published var tpScanning = false          // 圆屏扫描窗口是否进行中（绑定由用户手动指定）
    @Published var tpScanState = 0             // 0 空闲 1 扫描中 2 刚完成一次绑定 3 窗口结束
    @Published var tpScanRemain = 0            // 扫描窗口剩余秒数
    @Published var tpScanNote = ""             // 最近一次扫描结果提示
    @Published var tpCands: [TpCandidate] = [] // 圆屏扫描窗口内扫到的候选传感器
    @Published var tpLastRefresh: Date? = nil   // 最近一次拿到固件数值的时刻
    @Published var tpRefreshing = false         // 已发 #TPG、等待固件回包
    @Published var tpLowBar = 1.85              // 低压报警阈值（bar）
    @Published var tpHighTemp = 70              // 高温报警阈值（°C）
    // 手机转发：手机自己扫传感器（省圆屏蓝牙承载），按厂商编号绑定轮位后每 2 秒转发给圆屏
    @Published var tpRelayOn = false
    @Published var tpRelayNote = ""
    static let tpAutoRefreshInterval: TimeInterval = 300   // 每 5 分钟自动刷新一次
    struct TpCandidate: Identifiable {
        let id: String          // MAC
        let rssi: Int
        let bar: Double?        // 能解析出胎压才有值
        let temp: Int?
        let boundSlot: Int      // 固件告知的已绑轮位：-1 未绑 / 0 前轮 / 1 后轮
        let name: String
        let vid: String         // 厂商编号（广播里从不变化的字节，? = 还没学到）
        let raw: String         // 原始厂商数据 hex
        let frames: Int         // 已收到的广播帧数
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var txChar: CBCharacteristic?
    private var wantConnected = true
    private var handshake=BleHandshakeClock()
    private var connectionRetries=0
    private var retryAfter=0.0

    // 发送队列
    private struct Out { let key: String?; var data: Data }
    private var queue: [Out] = []
    private var bulkQ = BleBulkWriteQueue()
    private var bulkWriteSerial = 0
    private var bulkBarrier = BleBulkBarrier()
    private var mapReceipt=BleMapReceipt()
    private var mapMeter=BleMapWireMeter()
    private var lastWasCommand=false
    private var lastBackpressureAt=0.0
    var mapBytesPerSecond:Double? {mapMeter.rate}
    private var lastState: [String: String] = [:]          // 文字状态（重连后补发）
    private var stateOrder: [String] = []
    private var lastImg: [Int: (w: Int, h: Int, data: Data)] = [:]
    private var imgId = [Int](repeating: 0, count: 13)
    private var phoneClock=PhoneClockSync()
    private var clockWriteID=0
    private var clockObserver:NSObjectProtocol?
    private var heartbeat: Timer?
    private var lastWriteAt = Date.distantPast
    private var writePacer = BleWritePacer()
    private var pumpScheduled = false
    private var lastBulkProgressAt=0.0
    private var attWriteStartedAt=0.0
    private var lastATTTraceAt=0.0

    /// 圆屏发来的通知（主线程回调）
    var onNotify: ((String) -> Void)?

    override init() {
        super.init()
        // v1.0.56：绑定过前后轮后，打开 App 自动开始「手机接收并转发」，不用再手动点开始。
        // 圆屏没连上也没关系：#TPE,1 已记入状态表，连上后自动补发；#TP 由 2 秒定时器持续推送。
        if !tpPhoneVidFront.isEmpty || !tpPhoneVidRear.isEmpty { tpRelaySet(true) }
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "motonav.central"])
        clockObserver=NotificationCenter.default.addObserver(forName:UIApplication.significantTimeChangeNotification,object:nil,queue:.main){[weak self] _ in self?.syncPhoneClock(force:true)}
        heartbeat = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.syncPhoneClock()
            self?.checkConnectionSetup()
            self?.requestBuildingCapability()
            MusicBridge.shared.syncLyrics()
            MusicBridge.shared.pollMetadata()
            guard let self = self, self.isReady, self.queue.isEmpty, !self.bulkQ.hasData,
                  Date().timeIntervalSince(self.lastWriteAt) > 1.5 else { return }
            self.send("P")
        }
    }

    var bluetoothAvailable:Bool {central.state == .poweredOn}

    var connectionSummary:String {
        if isReady {
            if !verified { return "请按圆屏提示完成配对" }
            let name=screenName.isEmpty ? "圆屏":screenName
            return name+" 已连接"+(screenBattery.map{" · \($0)%"+(screenCharging ? " 充电中":"")} ?? "")
        }
        if status.contains("权限") { return "请在 iPhone 设置中允许蓝牙访问" }
        if status.contains("没打开") { return "请打开 iPhone 蓝牙" }
        if status.contains("搜索") { return "正在搜索圆屏…" }
        if status.contains("连接") && !status.contains("未连接") { return "正在连接圆屏…" }
        if status.contains("不可用") || status.contains("找不到") { return "圆屏暂不可用，请检查电源后重试" }
        return "圆屏未连接"
    }

    // MARK: - 连接

    func beginScreenSelection() {
        choosingScreen=true;availableScreens=[];screenChoices=[:]
        if let p=peripheral {addScreenChoice(p)}
        guard central.state == .poweredOn else{return}
        central.scanForPeripherals(withServices:[serviceUUID],options:nil)
    }
    func endScreenSelection() {
        guard choosingScreen else{return}
        choosingScreen=false;central.stopScan()
        if wantConnected && (peripheral == nil || peripheral?.state == .disconnected) {connect()}
    }
    private func addScreenChoice(_ p:CBPeripheral) {
        screenChoices[p.identifier]=p
        if !availableScreens.contains(where:{$0.id==p.identifier}) {
            availableScreens.append(ScreenChoice(id:p.identifier,name:p.name ?? "MotoPeek 圆屏"))
        }
    }
    func selectScreen(_ id:UUID) {
        guard central.state == .poweredOn,let chosen=screenChoices[id] else{return}
        choosingScreen=false;central.stopScan()
        if peripheral === chosen,chosen.state == .connected {return}
        if let old=peripheral {central.cancelPeripheralConnection(old)}
        peripheral=nil;wantConnected=true;connectionRetries=0;retryAfter=0
        UserDefaults.standard.set(id.uuidString,forKey:"ble_peripheral")
        attach(chosen)
    }
    func forgetOtherPhones() {
        guard isReady,verified else{return}
        sendOnce("#UNPAIR")
    }

    func connect() {
        connectionRetries=0;retryAfter=0
        wantConnected = true
        guard central.state == .poweredOn else { status = "蓝牙没打开"; return }
        if let p = peripheral,p.state == .connected {
            if !isReady { discover(p) };return
        }
        if let p = peripheral,p.state == .connecting { return }
        // 先找系统已经连着的（比如 App 重启后）
        let known = central.retrieveConnectedPeripherals(withServices: [serviceUUID])
        if let p = known.first { attach(p); return }
        if let idStr = UserDefaults.standard.string(forKey: "ble_peripheral"), let id = UUID(uuidString: idStr),
           let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            attach(p)                                   // 直接连上次那块（不用扫描，圆屏开机就自动连上）
            return
        }
        status = "正在搜索圆屏…"
        central.scanForPeripherals(withServices: [serviceUUID], options: nil)
    }

    func disconnect() {
        wantConnected = false
        handshake.begin(.idle,now:ProcessInfo.processInfo.systemUptime)
        central.stopScan()
        if let p = peripheral { central.cancelPeripheralConnection(p) }
    }

    private func attach(_ p: CBPeripheral) {
        isReady = false; txNotifyReady = false
        screenName=p.name ?? "MotoPeek";screenBattery=nil;screenCharging=false
        buildingsSupported = false
        mediaHIDSupported = false; mediaHIDReady = false; mediaHIDMode = false; mediaLyricsSupported = false; mediaLyricsActive = false; mediaAMSControls = 0; verified = false; buildingProbe.reset()
        MusicBridge.shared.resetAMS()
        peripheral = p
        p.delegate = self
        rxChar=nil;txChar=nil
        if p.state == .connected { discover(p);return }
        status = "正在连接…"
        handshake.begin(.connecting,now:ProcessInfo.processInfo.systemUptime)
        central.connect(p, options: nil)
    }

    private func discover(_ p: CBPeripheral) {
        guard p === peripheral else { return }
        status="已连接，正在读取圆屏服务…"
        handshake.begin(.services,now:ProcessInfo.processInfo.systemUptime)
        p.discoverServices([serviceUUID])
    }
    private func checkConnectionSetup() {
        guard wantConnected,central.state == .poweredOn,handshake.expired(now:ProcessInfo.processInfo.systemUptime) else { return }
        connectionRetries += 1
        retryAfter=ProcessInfo.processInfo.systemUptime+(connectionRetries>=3 ? 30 : 2)
        if connectionRetries>=3 { status="圆屏暂不可用，稍后自动重试；也可点连接重试" }
        else { status="连接步骤超时，正在重新连接（\(connectionRetries)/3）" }
        if let p=peripheral {central.cancelPeripheralConnection(p)}
    }
    private func retryConnection(_ p:CBPeripheral) {
        let delay=max(0,retryAfter-ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline:.now()+delay){[weak self] in
            guard let self=self,self.wantConnected,!self.choosingScreen,self.central.state == .poweredOn,self.peripheral === p,p.state == .disconnected else{return}
            self.attach(p)
        }
    }

    private func requestBuildingCapability() {
        guard buildingProbe.next(ready: isReady && txNotifyReady, supported: buildingsSupported, now: Date().timeIntervalSinceReferenceDate) else { return }
        sendOnce("#GB?")
    }

    func retryBuildingCapability() { buildingProbe.reset(); requestBuildingCapability() }

    var maxWrite: Int {
        guard let p = peripheral else { return 20 }
        let response = rxChar?.properties.contains(.write) == true ? p.maximumWriteValueLength(for: .withResponse) : MAX_WRITE
        return min(min(p.maximumWriteValueLength(for: .withoutResponse), response), MAX_WRITE)
    }

    func syncPhoneClock(force:Bool=false) {
        guard isReady,verified else{return}
        let now=Date()
        if let message=phoneClock.message(wall:now.timeIntervalSince1970,uptime:ProcessInfo.processInfo.systemUptime,
            offset:TimeZone.current.secondsFromGMT(for:now),force:force){sendClock(message)}
    }
    private func sendClock(_ message:String) {
        guard isReady,let p=peripheral,let rx=rxChar else {return}
        let data=Data(message.utf8)
        // #TIME is 22 bytes in UTC+8, exceeding a default 20-byte command write.
        // Share the existing one-in-flight ATT queue so this write is acknowledged
        // and never overlaps a map's acknowledged write. It is not an M packet.
        if rx.properties.contains(.write),data.count<=p.maximumWriteValueLength(for:.withResponse) {
            clockWriteID=(clockWriteID+1)&255
            bulkQ.replace(type:0,id:clockWriteID,packets:[data],prioritize:true)
            pump()
        } else if data.count<=p.maximumWriteValueLength(for:.withoutResponse) {sendOnce(message)}
    }

    // MARK: - 发送

    private func keyOf(_ msg: String) -> String {
        if msg.hasPrefix("#") { return String(msg.split(separator: ",", maxSplits: 1).first ?? "") }
        if msg == "P" { return "P" }
        return "NAV"                                    // 导航方向、到达 A、清屏 C
    }

    // MARK: - 胎压扫描/绑定（都是一次性动作指令，不能进重连补发队列）

    /// 立即刷新一次实时胎压：固件立刻回 T,TPMS,D。
    /// live=false（手动按钮）：带转圈；live=true（页面 3 秒轮询）：静默拉取不打扰
    func tpRefresh(live: Bool = false) {
        guard isReady else { return }
        if live {
            send("#TPG")
        } else {
            tpRefreshing = true
            sendOnce("#TPG")
            // 兜底：2 秒没回包就结束转圈，避免按钮一直转
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.tpRefreshing = false
            }
        }
    }
    /// 距上次刷新是否已超过自动刷新间隔（进入页面时用：过期就先拉一次）
    var tpRefreshStale: Bool {
        guard let last = tpLastRefresh else { return true }
        return Date().timeIntervalSince(last) >= Self.tpAutoRefreshInterval
    }

    /// 胎压页可见期间的实时轮询间隔：数值变化 3 秒内跟进（BLE 文本查询流量极小）
    static let tpLiveRefreshInterval: TimeInterval = 3

    /// 设置报警阈值：压力低于 lowBar 或温度高于 highTemp 时圆屏报警并写 NVS
    func tpSetLimits(lowBar: Double, highTemp: Int) {
        let lo = max(1.00, min(3.00, lowBar))
        let hi = max(40, min(100, highTemp))
        tpLowBar = lo; tpHighTemp = hi
        sendOnce("#TPL,\(Int(round(lo * 100))),\(hi)")
    }

    /// 开始扫描：固件开 60 秒扫描窗口，把扫到的胎压广播逐个上报成候选。
    /// 固件不会自动绑定，用户在候选列表里手动点「设为前轮 / 设为后轮」。
    func tpStartScan() {
        guard isReady else { return }
        sendOnce("#TPS")
        tpScanning = true; tpScanState = 1; tpScanRemain = 60; tpCands = []
        tpScanNote = "扫描中…给传感器通电，然后在下方列表里手动指定它装在哪个轮"
    }
    /// 取消当前扫描
    func tpCancelScan() {
        sendOnce("#TPC")
        tpScanning = false; tpScanState = 0
        tpScanNote = "已停止扫描"
    }
    /// 手动绑定：用户显式指定某个传感器装在哪个轮位（0 前轮 / 1 后轮）。
    /// 优先按厂商编号绑定（传感器换电池/重启后 MAC 会变），MAC 只用于编号重复时消歧。
    func tpBindManual(_ slot: Int, vid: String, mac: String) {
        guard isReady else { return }
        let v = vid == "?" ? "" : vid
        if v.isEmpty { sendOnce("#TPB,\(slot),\(mac)") }          // 还没学到编号：退回按 MAC 绑定
        else if mac.isEmpty { sendOnce("#TPB,\(slot),\(v)") }
        else { sendOnce("#TPB,\(slot),\(v),\(mac)") }
    }
    /// 解绑：slot 0=前轮 1=后轮，nil=两个都解
    func tpUnbind(_ slot: Int?) {
        sendOnce(slot.map { "#TPU,\($0)" } ?? "#TPU")
        if slot == nil || slot == 0 { tpMacFront = ""; tpVidFront = ""; tpFront = 0; tpFrontTemp = -99; tpFrontAlarm = 3 }
        if slot == nil || slot == 1 { tpMacRear = ""; tpVidRear = ""; tpRear = 0; tpRearTemp = -99; tpRearAlarm = 3 }
    }

    // MARK: - 手机转发（推荐）：手机自己扫传感器 → 按厂商编号绑定轮位 → 每 2 秒转发给圆屏
    // 圆屏蓝牙承载有限，手机转发时圆屏不再常开扫描；手机不在时圆屏才用自己绑定的传感器独立报警。

    @Published var tpPhoneVidFront = UserDefaults.standard.string(forKey: "tp.phone.vid.front") ?? ""
    @Published var tpPhoneVidRear = UserDefaults.standard.string(forKey: "tp.phone.vid.rear") ?? ""
    var tpScanner: TpSensorScanner { TpSensorScanner.shared }
    private var tpRelayTimer: Timer?

    func tpRelaySet(_ on: Bool) {
        tpRelayOn = on
        tpRelayTimer?.invalidate(); tpRelayTimer = nil
        if on {
            TpSensorScanner.shared.start()
            send("#TPE,1")                                  // 告诉圆屏：数据由手机转发（记入状态表，重连/圆屏重启后自动补发）
            tpRelayTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.tpRelayPush()
            }
            tpRelayNote = "手机正在扫描传感器并转发给圆屏"
        } else {
            TpSensorScanner.shared.stop()
            send("#TPE,0")                                  // 圆屏恢复用自己绑定的传感器
            tpRelayNote = "已停止转发"
        }
    }
    func tpRelayBind(_ slot: Int, vid: String) {
        guard !vid.isEmpty else { tpRelayNote = "这个设备还没学到厂商编号，再扫一会儿"; return }
        if slot == 0 {
            if tpPhoneVidRear == vid { tpRelayNote = "这个编号已经绑在后轮"; return }
            tpPhoneVidFront = vid; UserDefaults.standard.set(vid, forKey: "tp.phone.vid.front")
            tpRelayNote = "已设为前轮（手机转发）"
        } else {
            if tpPhoneVidFront == vid { tpRelayNote = "这个编号已经绑在前轮"; return }
            tpPhoneVidRear = vid; UserDefaults.standard.set(vid, forKey: "tp.phone.vid.rear")
            tpRelayNote = "已设为后轮（手机转发）"
        }
        tpRelayPush()
    }
    func tpRelayUnbind(_ slot: Int?) {
        if slot == nil || slot == 0 { tpPhoneVidFront = ""; UserDefaults.standard.removeObject(forKey: "tp.phone.vid.front") }
        if slot == nil || slot == 1 { tpPhoneVidRear = ""; UserDefaults.standard.removeObject(forKey: "tp.phone.vid.rear") }
        tpRelayNote = "已解除手机侧绑定"
        tpRelayPush()
    }
    func tpRelayPush() {
        guard tpRelayOn else { return }
        let now = Date()
        func read(_ vid: String) -> (Double, Int, Int) {          // 压力、温度、报警等级
            guard !vid.isEmpty,
                  let s = TpSensorScanner.shared.sensors.first(where: { $0.vid == vid }),
                  now.timeIntervalSince(s.lastSeen) <= 12,
                  let b = s.bar else { return (0, -99, 3) }       // 12 秒没广播 = 离线
            let t = s.temp ?? -99
            return (b, t, BleLink.tpAlarm(bar: b, temp: t, lowBar: tpLowBar, highTemp: tpHighTemp))
        }
        let f = read(tpPhoneVidFront), r = read(tpPhoneVidRear)
        let msg = "#TP,\(Int(f.0 * 100)),\(f.2),\(Int(r.0 * 100)),\(r.2),\(f.1),\(r.1)"
        if isReady { sendOnce(msg) }
        // 本地也更新一份，界面不用等圆屏回包
        tpFront = f.0; tpFrontTemp = f.1; tpFrontAlarm = f.2
        tpRear = r.0; tpRearTemp = r.1; tpRearAlarm = r.2
        tpLastRefresh = now
    }

    private var tpLastScanPush = Date.distantPast
    /// v1.0.55：扫描收到传感器广播时顺手转发一次（节流 1 秒）。
    /// App 退后台/锁屏时系统定时器可能被挂起，2 秒周期转发会停；
    /// 靠广播事件驱动兜底，圆屏就不会因收不到 #TP 而误显示离线。
    func tpRelayPushFromScan() {
        guard tpRelayOn else { return }
        let now = Date()
        guard now.timeIntervalSince(tpLastScanPush) >= 1.0 else { return }
        tpLastScanPush = now
        tpRelayPush()
    }
    /// 报警等级与固件保持一致：0 正常 1 偏低 2 危险 3 离线
    static func tpAlarm(bar: Double, temp: Int, lowBar: Double, highTemp: Int) -> Int {
        if bar <= 0 { return 3 }
        if bar <= lowBar || temp > highTemp { return 2 }
        if bar < lowBar + 0.15 { return 1 }
        return 0
    }

    /// 发一条文字消息（同类型只留最新）
    func send(_ msg: String) {
        if msg.hasPrefix("#TIME,"){sendClock(msg);return}
        let k = keyOf(msg)
        if msg == "C" {                                 // 清屏：状态全部忘掉（亮度、风格、方向这些设置除外）
            let keep: Set<String> = ["#b", "#t", "#BC", "#R", "#Q", "#n", "#m", "#r", "#w"]
            lastState = lastState.filter { keep.contains($0.key) }
            stateOrder = stateOrder.filter { keep.contains($0) }
            lastImg.removeAll()
            queue.removeAll { $0.key?.hasPrefix("B") == true }
        }
        if k != "P" {
            if lastState[k] == nil { stateOrder.append(k) }
            lastState[k] = msg
        }
        enqueue(k, Data(msg.utf8))
        pump()
    }

    /// 只发一次、不记下来重连后补发（屏幕速度 #q、快速刷屏 #f：圆屏收到会存起来并重启，补发会造成反复重启）
    func sendOnce(_ msg: String) {
        enqueue(keyOf(msg), Data(msg.utf8))
        pump()
    }

    /// 圆屏屏幕数据线速度 40 / 60 / 80 MHz（圆屏保存后自动重启）
    func setScreenMHz(_ v: Int) {
        guard [40, 60, 80].contains(v) else { return }
        screenMHz = v
        sendOnce("#q,\(v)")
    }

    /// 快速刷屏开 / 关（圆屏保存后自动重启）
    func setScreenFast(_ on: Bool) {
        screenFast = on ? 1 : 0
        sendOnce(on ? "#f,1" : "#f,0")
    }

    /// Drop cached weather before resetting the screen; reconnect must not replay stale data.
    func clearWeather() {
        let slots = [3, 4, 7, 8, 9, 10, 11]
        for key in ["#W", "#WX"] { lastState.removeValue(forKey: key) }
        stateOrder.removeAll { $0 == "#W" || $0 == "#WX" }
        for slot in slots { lastImg.removeValue(forKey: slot) }
        queue.removeAll { out in
            guard let key = out.key else { return false }
            return key == "#W" || key == "#WX" || slots.contains { key.hasPrefix("B\($0):") }
        }
        for slot in slots { enqueueImage(slot: slot, w: 0, h: 0, data: Data()) }
        sendOnce("#WXRESET")
    }

    /// Remove queued/cached lyrics before an OFF command; no media-mode command here.
    func sendLyricsMode(_ message: String) {
        if message == "#ML,0" {
            queue.removeAll { $0.key == "#LY" || $0.key?.hasPrefix("B12:") == true }
            lastState.removeValue(forKey: "#LY"); stateOrder.removeAll { $0 == "#LY" }
        }
        send(message)
        if message == "#ML,0" { sendImage(slot: 12, w: 0, h: 0, data: Data()) }
    }

    /// 发一张文字图片（4 位灰度，两个像素一个字节）；w = 0 表示清空这一栏
    func sendImage(slot: Int, w: Int, h: Int, data: Data) {
        guard imgId.indices.contains(slot) else { return }
        lastImg[slot] = (w, h, data)
        enqueueImage(slot: slot, w: w, h: h, data: data)
        pump()
    }

    /// 发一份小地图大块数据（地图块 / 路线）。同类型还没发完的旧数据直接作废。
    /// 每片：'M' 类型 编号 总片数(2) 片序号(2) 总字节(4) 偏移(4) + 数据
    func sendBulk(type: Int, id: Int, data: Data) {
        guard isReady else { return }
        if type==3,bulkPending(type:type,id:id) {return}
        let payload = maxWrite - BULK_HEADER
        if payload < 100 { return }                     // 没协商到大数据包就不发
        let parts = (data.count + payload - 1) / payload
        if parts == 0 || parts > 4000 { return }
        let total = data.count
        MapPipelineTrace.event("bulk-queued",["type":type,"id":id,"bytes":total,"parts":parts,"maxWrite":maxWrite,"payload":payload])
        var packets: [Data] = []
        for p in 0..<parts {
            let off = p * payload
            let len = min(payload, total - off)
            var pkt = Data([UInt8(ascii: "M"), UInt8(type), UInt8(id & 0xFF),
                            UInt8(parts & 0xFF), UInt8((parts >> 8) & 0xFF), UInt8(p & 0xFF), UInt8((p >> 8) & 0xFF),
                            UInt8(total & 0xFF), UInt8((total >> 8) & 0xFF), UInt8((total >> 16) & 0xFF), UInt8((total >> 24) & 0xFF),
                            UInt8(off & 0xFF), UInt8((off >> 8) & 0xFF), UInt8((off >> 16) & 0xFF), UInt8((off >> 24) & 0xFF)])
            pkt.append(data.subdata(in: off..<(off + len)))
            packets.append(pkt)
        }
        if type==3,let tail=packets.last {
            mapReceipt.begin(id:id,tail:tail)
            mapMeter.begin(id:id,bytes:total,at:ProcessInfo.processInfo.systemUptime)
        }
        bulkQ.replace(type:type,id:id,packets:packets,prioritize:type==MapFeeder.TYPE_ROUTE)
        bulkKB += total / 1024
        pump()
    }

    /// 还有大块数据没发完
    var bulkPending: Bool {bulkQ.hasData || (mapReceipt.current.map{mapReceipt.blocks(id:$0.id,now:ProcessInfo.processInfo.systemUptime)} ?? false)}
    func bulkPending(type:Int,id:Int)->Bool {
        bulkQ.contains(type:type,id:id) || (type==3 && mapReceipt.blocks(id:id,now:ProcessInfo.processInfo.systemUptime))
    }
    func cancelMapTransfers() {bulkQ.cancel(types:[1,3]);mapReceipt.reset();mapMeter.cancel()}
    func mapPayloadRemaining(id:Int)->Int {bulkQ.payloadRemaining(type:3,id:id)}
    @Published var bulkKB = 0                         // 累计发了多少 KB 地图数据（调试用）

    private func enqueue(_ key: String, _ data: Data) {
        if let i = queue.firstIndex(where: { $0.key == key }) { queue[i].data = data }
        else { queue.append(Out(key: key, data: data)) }
    }

    private func header(_ slot: Int, _ id: Int, _ part: Int, _ parts: Int, _ w: Int, _ h: Int, _ off: Int) -> Data {
        Data([UInt8(ascii: "B"), UInt8(slot), UInt8(id & 0xFF), UInt8(part), UInt8(parts),
              UInt8(w & 0xFF), UInt8((w >> 8) & 0xFF), UInt8(h & 0xFF),
              UInt8(off & 0xFF), UInt8((off >> 8) & 0xFF)])
    }

    private func enqueueImage(slot: Int, w: Int, h: Int, data: Data) {
        queue.removeAll { $0.key?.hasPrefix("B\(slot):") == true }
        imgId[slot] = (imgId[slot] + 1) & 0xFF
        let id = imgId[slot]
        if w == 0 || data.isEmpty {
            queue.append(Out(key: "B\(slot):\(id):0", data: header(slot, id, 0, 1, 0, 0, 0)))
            return
        }
        let payload = maxWrite - IMG_HEADER
        if payload < 16 { return }
        let parts = (data.count + payload - 1) / payload
        if parts > 32 { return }
        for p in 0..<parts {
            let off = p * payload
            let len = min(payload, data.count - off)
            var pkt = header(slot, id, p, parts, w, h, off)
            pkt.append(data.subdata(in: off..<(off + len)))
            queue.append(Out(key: "B\(slot):\(id):\(p)", data: pkt))
        }
    }

    /// Position/turn commands retain priority. Maps use one acknowledged ATT write at a time;
    /// decorative text bitmaps yield until the map transfer finishes.
    private func pump() {
        guard isReady, let p = peripheral, let rx = rxChar else { return }
        let responses = rx.properties.contains(.write)
        while true {
            let command = queue.firstIndex { $0.key?.hasPrefix("B") != true }
            let now=ProcessInfo.processInfo.systemUptime
            let head=bulkQ.peek
            let responseRequired=head.map{part -> Bool in
                guard responses else {return false}
                if part.type==0 || !rx.properties.contains(.writeWithoutResponse) {return true}
                let seq=Int(part.data[5])|Int(part.data[6])<<8
                let count=Int(part.data[3])|Int(part.data[4])<<8
                return bulkBarrier.requiresResponse(seq:seq,parts:count,retry:part.attempts>0)
            } ?? false
            let bulkReady=bulkQ.canStart && BleBulkBarrier.canStart(response:responseRequired,canWithout:p.canSendWriteWithoutResponse)
            let favorBulk=lastWasCommand && (command.map{queue[$0].key=="#p"} ?? false)
            let choice = BleOutboundPriority.choose(commandReady: command != nil && p.canSendWriteWithoutResponse,
                bulkReady:bulkReady,bulkPending:bulkQ.hasData,
                imageReady:!queue.isEmpty && p.canSendWriteWithoutResponse,favorBulk:favorBulk)
            if choice == .idle {
                if bulkQ.canStart,!bulkReady,now-lastBackpressureAt>=1 {
                    lastBackpressureAt=now
                    MapPipelineTrace.event("bulk-backpressure",["canWithout":p.canSendWriteWithoutResponse,"needsResponse":responseRequired,"bulkQueued":bulkQ.queuedCount])
                }
                return
            }
            guard writePacer.take(now: now) else {
                if !pumpScheduled {
                    pumpScheduled = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + writePacer.delay(now: now)) { [weak self] in
                        guard let self = self else { return }
                        self.pumpScheduled = false; self.pump()
                    }
                }
                return
            }
            if choice == .bulk, let part = bulkQ.next() {
                let clockCommand=part.type == 0
                let seq = clockCommand ? 0 : Int(part.data[5]) | Int(part.data[6]) << 8
                let parts = clockCommand ? 1 : Int(part.data[3]) | Int(part.data[4]) << 8
                lastWasCommand=false
                let response = responses && (clockCommand || !rx.properties.contains(.writeWithoutResponse) || bulkBarrier.needsResponse(seq: seq, parts: parts,
                    retry: part.attempts > 1, commandReady: p.canSendWriteWithoutResponse))
                traceBulk(part, event: "bulk-write", response: response)
                if part.type==3,seq==parts-1 {mapMeter.tailIssued(id:part.id)}
                if response {
                    bulkWriteSerial += 1; let serial = bulkWriteSerial
                    attWriteStartedAt=ProcessInfo.processInfo.systemUptime
                    p.writeValue(part.data, for: rx, type: .withResponse)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self = self, self.isReady, self.bulkWriteSerial == serial, self.bulkQ.inFlight != nil else { return }
                        MapPipelineTrace.event("bulk-write-timeout", ["type": part.type, "id": part.id])
                        self.isReady = false; self.central.cancelPeripheralConnection(p)
                    }
                } else {
                    p.writeValue(part.data, for: rx, type: .withoutResponse)
                    _ = bulkQ.complete(success: true)
                    mapPartCompleted(part)
                }
            } else {
                lastWasCommand=choice == .command
                let o = queue.remove(at: choice == .command ? command! : 0)
                p.writeValue(o.data, for: rx, type: .withoutResponse)
                sentCount += 1
                if o.key?.hasPrefix("B") != true, o.key != "P" { lastSent = String(data: o.data, encoding: .utf8) ?? "" }
            }
            lastWriteAt = Date()
        }
    }

    private func mapPartCompleted(_ part:BleBulkWriteQueue.Part) {
        guard part.type==3,part.data.count>=BULK_HEADER else {return}
        let seq=Int(part.data[5])|Int(part.data[6])<<8, count=Int(part.data[3])|Int(part.data[4])<<8
        guard seq==count-1 else {return}
        let now=ProcessInfo.processInfo.systemUptime
        if let result=mapMeter.finish(id:part.id,at:now) {
            MapPipelineTrace.event("map-wire-finished",["id":part.id,"bytes":result.bytes,"seconds":result.seconds,"rate":mapMeter.rate ?? 0])
        }
        if mapReceipt.wireFinished(id:part.id,at:now) {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.3){[weak self] in self?.pollMapReceipt()}
        }
    }
    private func pollMapReceipt() {
        guard isReady,mapReceipt.waiting else {return}
        let now=ProcessInfo.processInfo.systemUptime
        if let id=mapReceipt.expire(now:now) {
            MapPipelineTrace.event("map-receipt-timeout",["id":id]);return
        }
        if let probe=mapReceipt.probe(now:now) {
            MapPipelineTrace.event("map-receipt-probe",["id":probe.id,"probe":probe.probes,"bytes":probe.tail.count])
            bulkQ.replace(type:3,id:probe.id,packets:[probe.tail],prioritize:true);pump()
        }
        if mapReceipt.waiting {DispatchQueue.main.asyncAfter(deadline:.now()+0.3){[weak self] in self?.pollMapReceipt()}}
    }
    private func traceBulk(_ part: BleBulkWriteQueue.Part, event: String, response: Bool = true) {
        guard part.type != 0 else {return}
        guard part.data.count >= BULK_HEADER else { return }
        let seq = Int(part.data[5]) | Int(part.data[6]) << 8
        let count = Int(part.data[3]) | Int(part.data[4]) << 8
        let now=ProcessInfo.processInfo.systemUptime
        if seq == 0 || seq == count - 1 || part.attempts > 1 || now-lastBulkProgressAt>=1 {
            lastBulkProgressAt=now
            MapPipelineTrace.event(event, ["type": part.type, "id": part.id, "seq": seq, "parts": count,
                "attempt": part.attempts, "response": response, "commandsQueued": queue.count, "bulkQueued": bulkQ.queuedCount])
        }
    }

    /// 连上后：设置类消息放最前，再补发其他状态和文字图片
    private func onLinkReady() {
        guard !isReady, txNotifyReady else { return }
        isReady = true
        MapPipelineTrace.event("link-ready",["maxWrite":maxWrite,"ready":true])
        handshake.begin(.ready,now:ProcessInfo.processInfo.systemUptime)
        connectionRetries=0
        writePacer.reset()
        status = "已连接（数据包 \(maxWrite) 字节）"
        queue.removeAll()
        phoneClock=PhoneClockSync()
        bulkQ.reset(); bulkBarrier.reset(); bulkWriteSerial += 1
        mapReceipt.reset();mapMeter.reset();lastWasCommand=false
        if let b = lastState["#b"] { enqueue("#b", Data(b.utf8)) }
        for k in stateOrder where k != "#b" { if let v = lastState[k] { enqueue(k, Data(v.utf8)) } }
        for (slot, img) in lastImg { enqueueImage(slot: slot, w: img.w, h: img.h, data: img.data) }
        pump()
        Settings.shared.pushAll()
        requestBuildingCapability()
        MapFeeder.shared.resendAll()                    // 圆屏可能重启过：地图块和路线重发
    }
}

// MARK: - CoreBluetooth 回调

extension BleLink: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state != .poweredOn {
            isReady = false; txNotifyReady = false; buildingsSupported = false; mediaHIDSupported = false; mediaHIDReady = false; mediaHIDMode = false; mediaLyricsSupported = false; mediaLyricsActive = false; mediaAMSControls = 0; verified = false; buildingProbe.reset()
        MusicBridge.shared.resetAMS()
        }
        switch c.state {
        case .poweredOn: if wantConnected { connect() }
        case .unauthorized: status = "没有蓝牙权限：到“设置 → MotoPeek”里打开蓝牙"
        case .poweredOff: status = "蓝牙没打开"
        default: status = "蓝牙不可用"
        }
    }

    func centralManager(_ c: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = ps.first {
            peripheral = p
            p.delegate = self
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if choosingScreen {addScreenChoice(p);return}
        guard wantConnected else{return}
        if let current=peripheral,current.state == .connected || current.state == .connecting {return}
        c.stopScan()
        attach(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard p === peripheral else { return }
        status = "已连接，正在读取服务…"
        UserDefaults.standard.set(p.identifier.uuidString, forKey: "ble_peripheral")
        discover(p)
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p === peripheral else { return }
        status = "连接失败，重试中…"
        mediaHIDSupported = false; mediaHIDReady = false; mediaHIDMode = false; mediaLyricsSupported = false; mediaLyricsActive = false; mediaAMSControls = 0; verified = false; buildingProbe.reset(); txNotifyReady = false
        MusicBridge.shared.resetAMS()
        isReady = false
        connectionRetries+=1
        retryAfter=ProcessInfo.processInfo.systemUptime+(connectionRetries>=3 ? 30 : 2)
        handshake.begin(.idle,now:ProcessInfo.processInfo.systemUptime)
        if connectionRetries>=3 {status="圆屏暂不可用，稍后自动重试"}
        if wantConnected { retryConnection(p) }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p === peripheral else { return }
        screenBattery=nil;screenCharging=false
        MapPipelineTrace.event("link-disconnected",["ready":false])
        isReady = false
        tpRefreshing = false
        bulkQ.reset(); bulkBarrier.reset(); bulkWriteSerial += 1
        mapReceipt.reset();mapMeter.reset();lastWasCommand=false
        buildingsSupported = false
        mediaHIDSupported = false; mediaHIDReady = false; mediaHIDMode = false; mediaLyricsSupported = false; mediaLyricsActive = false; mediaAMSControls = 0; verified = false; buildingProbe.reset(); txNotifyReady = false
        MusicBridge.shared.resetAMS()
        MapFeeder.shared.onBuildingCapability()
        rxChar = nil;txChar=nil
        status = wantConnected ? "断开了，等圆屏回来自动重连…" : "未连接"
        handshake.begin(.idle,now:ProcessInfo.processInfo.systemUptime)
        if wantConnected { retryConnection(p) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === peripheral else { return }
        guard let s = p.services?.first(where: { $0.uuid == serviceUUID }) else { status = "找不到圆屏的服务"; return }
        p.discoverCharacteristics([rxUUID, txUUID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === peripheral else { return }
        handshake.begin(.notifications,now:ProcessInfo.processInfo.systemUptime)
        for ch in s.characteristics ?? [] {
            if ch.uuid == rxUUID { rxChar = ch }
            if ch.uuid == txUUID {
                txChar=ch
                txNotifyReady = ch.isNotifying
                if !ch.isNotifying { p.setNotifyValue(true, for: ch) }
            }
        }
        if rxChar != nil {
            if txNotifyReady { onLinkReady() } else { status = "正在打开圆屏通知通道…" }
        } else { status = "找不到圆屏的收件通道" }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard p === peripheral else { return }
        guard ch === txChar else { return }
        txNotifyReady = error == nil && ch.isNotifying
        guard txNotifyReady else { isReady = false; status = "圆屏通知通道未就绪，请重新连接"; return }
        if rxChar != nil { onLinkReady() }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { pump() }

    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard p === peripheral, ch === rxChar, let part = bulkQ.inFlight else { return }
        let now=ProcessInfo.processInfo.systemUptime
        if part.type != 0,now-lastATTTraceAt>=1 {
            lastATTTraceAt=now
            MapPipelineTrace.event("att-response",["type":part.type,"id":part.id,"elapsed":max(0,now-attWriteStartedAt),"bulkQueued":bulkQ.queuedCount])
        }
        traceBulk(part, event: error == nil ? "bulk-write-response" : "bulk-write-error")
        bulkBarrier.reset()
        let result=bulkQ.complete(success:error == nil)
        if error==nil {mapPartCompleted(part)}
        else if result == .failed,part.type==3 {mapReceipt.reset();mapMeter.cancel()}
        pump()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard p === peripheral else { return }
        guard ch === txChar,error == nil, let d = ch.value else { return }
        if d.first == 0xa6 { MusicBridge.shared.receiveAMS(d); return }
        guard let raw = String(data: d, encoding: .utf8) else { return }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if BleAuthenticatedReply.accepts(s), !verified {
            verified = true; syncPhoneClock(force:true); buildingProbe.reset(); requestBuildingCapability(); Settings.shared.pushAll(); MapFeeder.shared.resendAll()
        }
        if s == "U,1" {return}
        if s == "CAP,HID,1" {
            mediaHIDSupported = true
            sendOnce("#AMS?")
            MusicBridge.shared.syncMode(); MusicBridge.shared.refresh(force: true); return
        }
        if s == "CAP,LYR,1" {
            mediaLyricsSupported = true
            MusicBridge.shared.syncMode(); MusicBridge.shared.refresh(force: true); return
        }
        if s == "CAP,BLD,1" {
            if !buildingsSupported { buildingsSupported = true; MapFeeder.shared.onBuildingCapability() }
            return
        }
        // 胎压报警联动：圆屏确认危险后自动跳页并发 T,TPMS,ALERT，手机循环播报警音
        if s == "T,TPMS,ALERT" { Speech.shared.startTireAlarm(); return }
        if s == "T,TPMS,MUTE" || s == "T,TPMS,ALERT_OFF" { Speech.shared.stopTireAlarm(); return }
        // 圆屏上报实时胎压：T,TPMS,D,前bar×100,前报警,后bar×100,后报警,前温,后温,报警原因(bit0低压/bit1高温)
        if s.hasPrefix("T,TPMS,D,") {
            let p = s.split(separator: ",").map(String.init)
            if p.count >= 9 {
                tpFront = (Double(p[3]) ?? 0) / 100.0
                tpFrontAlarm = Int(p[4]) ?? 3
                tpRear = (Double(p[5]) ?? 0) / 100.0
                tpRearAlarm = Int(p[6]) ?? 3
                tpFrontTemp = Int(p[7]) ?? -99
                tpRearTemp = Int(p[8]) ?? -99
            }
            tpLastRefresh = Date()
            tpRefreshing = false
            return
        }
        // 固件当前报警阈值：T,TPMS,LIM,低压bar×100,高温C
        // 字段下标：0=T 1=TPMS 2=LIM 3=低压 4=高温
        if s.hasPrefix("T,TPMS,LIM,") {
            let p = s.split(separator: ",").map(String.init)
            guard p.count >= 5 else { return }
            if let lo = Int(p[3]) { tpLowBar = Double(lo) / 100.0 }
            if let hi = Int(p[4]) { tpHighTemp = hi }
            return
        }
        // 已绑定 MAC：T,TPMS,MAC,前MAC|?,后MAC|?（? = 未绑定）
        // 字段下标：0=T 1=TPMS 2=MAC 3=前轮 4=后轮
        if s.hasPrefix("T,TPMS,MAC,") {
            let p = s.split(separator: ",").map(String.init)
            guard p.count >= 5 else { return }
            tpMacFront = p[3] == "?" ? "" : p[3]
            tpMacRear = p[4] == "?" ? "" : p[4]
            return
        }
        // 已绑定厂商编号：T,TPMS,VID,前编号|?,后编号|?（? = 未绑定或仅按 MAC 绑定）
        if s.hasPrefix("T,TPMS,VID,") {
            let p = s.split(separator: ",").map(String.init)
            guard p.count >= 5 else { return }
            tpVidFront = p[3] == "?" ? "" : p[3]
            tpVidRear = p[4] == "?" ? "" : p[4]
            return
        }
        // 绑定失败原因：T,TPMS,BINDERR,轮位,原因（1 没找到该编号 2 编号重复 3 与另一轮位相同 4 未识别为胎压广播 5 编号太短已退回 MAC）
        if s.hasPrefix("T,TPMS,BINDERR,") {
            let p = s.split(separator: ",").map(String.init)
            guard p.count >= 5 else { return }
            let why = Int(p[4]) ?? 0
            let msg: String
            switch why {
            case 1: msg = "绑定失败：圆屏候选列表里没有这个编号，请重新扫描"
            case 2: msg = "绑定失败：有两台设备编号相同，请改用圆屏 MAC 绑定"
            case 3: msg = "绑定失败：这个编号已经绑在另一个轮位上"
            case 4: msg = "绑定失败：这台设备没识别出胎压广播"
            case 5: msg = "编号信息太少，已改按 MAC 绑定（换电池后可能掉线，建议多扫一会儿再绑）"
            default: msg = "绑定失败"
            }
            tpScanNote = msg
            return
        }
        // 扫描进度：T,TPMS,SCAN,轮位(恒-1),状态(0已停止/1扫描中/2刚绑定/3窗口结束),剩余秒,候选数
        if s.hasPrefix("T,TPMS,SCAN,") {
            let p = s.split(separator: ",").map(String.init)
            guard p.count >= 5 else { return }
            let state = Int(p[4]) ?? 0
            tpScanRemain = p.count >= 6 ? (Int(p[5]) ?? 0) : 0
            tpScanning = (state == 1)
            tpScanState = state
            if state == 1 {
                tpScanNote = "扫描中…给传感器通电，然后在下方列表里手动指定它装在哪个轮"
            } else if state == 2 {
                tpScanNote = "绑定已生效，可继续为另一个轮位挑选传感器"
            } else if state == 3 {
                tpScanNote = tpCands.isEmpty
                    ? "扫描结束，没有识别到胎压传感器"
                    : "扫描结束，请在列表里为传感器指定轮位"
            } else {
                tpScanNote = "已停止扫描"
            }
            return
        }
        // 扫描候选：T,TPMS,CAND,轮位(恒-1),MAC,RSSI,bar×100(-1=未识别),温度,已绑轮位(-1/0/1),名称,厂商编号,原始广播hex,帧数
        // 名称可能为空，必须保留空字段，否则下标会错位
        if s.hasPrefix("T,TPMS,CAND,") {
            let p = s.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard p.count >= 9 else { return }
            let mac = p[4]
            if mac.isEmpty { return }
            let bar100 = Int(p[6]) ?? -1
            let c = TpCandidate(id: mac,
                                rssi: Int(p[5]) ?? 0,
                                bar: bar100 >= 0 ? Double(bar100) / 100.0 : nil,
                                temp: bar100 >= 0 ? Int(p[7]) : nil,
                                boundSlot: Int(p[8]) ?? -1,
                                name: p[9],
                                vid: p.count >= 11 ? (p[10] == "?" ? "" : p[10]) : "",
                                raw: p.count >= 12 ? (p[11] == "?" ? "" : p[11]) : "",
                                frames: p.count >= 13 ? (Int(p[12]) ?? 0) : 0)
            // 同 MAC 原地更新（固件会在数值/编号变化时重报），保持列表实时
            if let i = tpCands.firstIndex(where: { $0.id == mac }) { tpCands[i] = c }
            else { tpCands.append(c) }
            return
        }
        let parts = s.split(separator: ",").map(String.init)
        if parts.first == "V",parts.count>=3 {
            screenBattery=Int(parts[1]).flatMap{(0...100).contains($0) ? $0:nil}
            screenCharging=parts[2]=="1"
            return
        }
        if parts.first == "ML", parts.count == 2, ["0", "1"].contains(parts[1]) {
            mediaLyricsActive = parts[1] == "1"
            MusicBridge.shared.lyricsReply(mediaLyricsActive); return
        }
        if parts.first == "AMC", parts.count == 2, let mask = Int(parts[1]) {
            mediaAMSControls = mask & 7; return
        }
        if parts.first == "HID", parts.count == 3 {
            mediaHIDMode = parts[1] == "1"; mediaHIDReady = parts[2] == "1"
            MusicBridge.shared.refresh(force: true); return
        }
        if parts.first == "K", parts.count >= 3, let t = Int(parts[1]), let id = Int(parts[2]) {
            MapPipelineTrace.event("map-receipt",["type":t,"id":id])
            if t==3 {
                if let result=mapMeter.finish(id:id,at:ProcessInfo.processInfo.systemUptime) {
                    MapPipelineTrace.event("map-wire-finished",["id":id,"bytes":result.bytes,"seconds":result.seconds,"rate":mapMeter.rate ?? 0])
                }
                mapReceipt.acknowledge(id:id)
            }
            bulkQ.acknowledge(type: t, id: id)
            MapFeeder.shared.onAck(type: t, id: id)
            return
        }
        if parts.first == "S", parts.count >= 4 {
            screenFps = parts[1]
            statAt = Date()
            var t = "小地图 \(parts[1]) 帧/秒（画一帧 \(parts[2]) 毫秒，推屏 \(parts[3]) 毫秒"
            if parts.count >= 5, let m = Int(parts[4]) { screenMHz = m; t += "，屏幕速度 \(m)MHz" }
            t += "）"
            if parts.count >= 8 {
                screenFast = Int(parts[7]) ?? -1
                t += "\n其中画地图 \(parts[5]) 毫秒，画边框和信息 \(parts[6]) 毫秒；快速刷屏\(parts[7] == "1" ? "开" : "关")"
            }
            if parts.count >= 10, parts[8] != "0" { t += "\n画地图里，高德底图占 \(parts[8]) 毫秒（\(parts[9]) 个核心一起画）" }
            screenStats = t
            return
        }
        onNotify?(s)
    }
}

/// 手机端胎压传感器扫描器：手机自己扫 BLE 广播（圆屏蓝牙承载有限），
/// 学习每台设备的「厂商编号」（广播里从不变化的字节），按编号绑定前/后轮后由 BleLink 转发给圆屏。
final class TpSensorScanner: NSObject, ObservableObject, CBCentralManagerDelegate {
    static let shared = TpSensorScanner()

    struct Sensor: Identifiable {
        var vid: String            // 厂商编号（稳定字节 hex；空 = 还没学到）
        var mac: String            // 本次广播地址（可能随换电池/重启变化）
        var rssi: Int
        var bar: Double?
        var temp: Int?
        var raw: String            // 原始厂商数据 hex（对照原厂 App 的编号用）
        var frames: Int
        var lastSeen: Date
        var id: String { vid.isEmpty ? mac : vid }
    }

    @Published private(set) var sensors: [Sensor] = []
    @Published private(set) var scanning = false

    private var central: CBCentralManager?
    private struct Learn { var md: [UInt8]; var vary: [Bool]; var frames: Int }
    private var learn: [String: Learn] = [:]          // 按广播地址学习
    private var byVid: [String: Sensor] = [:]
    private let mdMax = 24
    private var rescanTimer: Timer?

    /// v1.0.57：周期性重启扫描会话。iOS 即使 AllowDuplicatesKey 对同一设备
    /// 原地变化的载荷也派发得很迟钝（模拟器改数值要 stop/start 广播手机才收到）；
    /// 重启扫描 = 新会话，iOS 重新派发已见设备。纯接收端操作，不影响耳机/电台。
    private static let rescanInterval: TimeInterval = 15

    private func beginScan(_ c: CBCentralManager) {
        c.scanForPeripherals(withServices: nil,
                             options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func start() {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
        scanning = true
        guard let c = central, c.state == .poweredOn else { return }   // 状态回调里再开扫
        beginScan(c)
        if rescanTimer == nil {
            rescanTimer = Timer.scheduledTimer(withTimeInterval: Self.rescanInterval, repeats: true) { [weak self] _ in
                guard let self = self, self.scanning,
                      let c = self.central, c.state == .poweredOn else { return }
                c.stopScan()
                self.beginScan(c)
            }
        }
    }
    func stop() {
        rescanTimer?.invalidate(); rescanTimer = nil
        central?.stopScan()
        scanning = false
    }
    func clear() {
        learn.removeAll(); byVid.removeAll(); sensors = []
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn, scanning {
            beginScan(central)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              data.count >= 6 else { return }
        let md = [UInt8](data.prefix(mdMax))
        // 严格筛选：只收能解出胎压/温度的广播，其余（耳机/手环/信标/手机等）直接丢弃不显示
        guard let parsed = TpSensorScanner.parse(md) else { return }
        let mac = peripheral.identifier.uuidString

        var l = learn[mac] ?? Learn(md: md, vary: [Bool](repeating: false, count: md.count), frames: 0)
        if l.md.count == md.count {
            for i in 0..<md.count where l.md[i] != md[i] { l.vary[i] = true }   // 变化过的字节排除出编号
        } else {
            l = Learn(md: md, vary: [Bool](repeating: false, count: md.count), frames: 0)
        }
        for i in parsed.vary where i < l.vary.count { l.vary[i] = true }
        l.frames += 1
        learn[mac] = l

        var vid = ""
        for i in 0..<l.md.count where !l.vary[i] { vid += String(format: "%02X", l.md[i]) }
        let key = vid.isEmpty ? mac : vid
        var s = byVid[key] ?? Sensor(vid: vid, mac: mac, rssi: 0, bar: nil, temp: nil,
                                     raw: "", frames: 0, lastSeen: Date())
        s.vid = vid; s.mac = mac; s.rssi = RSSI.intValue
        s.raw = md.map { String(format: "%02X", $0) }.joined()
        s.frames = l.frames; s.lastSeen = Date()
        s.bar = parsed.bar; s.temp = parsed.temp
        byVid[key] = s
        // 按编号/地址固定顺序，不按 RSSI 实时排序，避免列表来回跳动点不中按钮
        sensors = byVid.values.sorted { ($0.vid.isEmpty ? $0.mac : $0.vid) < ($1.vid.isEmpty ? $1.mac : $1.vid) }
        // v1.0.55：真传感器每帧载荷都在变；收到绑定传感器的广播就事件驱动转发一次，
        // 兜底后台/锁屏时 2 秒定时器被系统挂起导致的转发中断
        BleLink.shared.tpRelayPushFromScan()
    }

    /// 广播解析：与固件 tpParse() 完全一致（严格帧内核 + 偏移自适应 + 启发式兜底）；
    /// vary 是承载压力/温度/电量/状态的字节下标（不能进厂商编号）
    static func parse(_ d: [UInt8]) -> (bar: Double, temp: Int, vary: [Int])? {
        func plausible(_ b: Double, _ t: Int) -> Bool { b > 0.3 && b < 9.0 && t > -30 && t < 90 }
        func rd32le(_ o: Int) -> UInt32 {
            UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
        }
        func rd16be(_ o: Int) -> UInt16 { (UInt16(d[o]) << 8) | UInt16(d[o + 1]) }
        let n = d.count
        // A. 严格帧内核（取 ra6070 / page7 并集）：帧标记 00 01 + 四道校验 + 偏移自适应
        func parseStrict(_ m: Int) -> (Double, Int, [Int])? {
            if m < 0 || m + 18 > n { return nil }
            if d[m] != 0x00 || d[m + 1] != 0x01 { return nil }         // ① 帧标记
            let status = d[m + 17]
            if status == 0xFF { return nil }                           // ② 无效帧
            let kPa = Double(rd32le(m + 8)) / 1000.0
            if kPa > 1500.0 { return nil }                             // ③ 上限拦错位；下限不拦(0 压=拆胎)
            let tempRaw = Int32(bitPattern: rd32le(m + 12))
            let tC = Double(tempRaw) / 100.0
            let tempValid = (tempRaw != 0) && (tC >= -60.0) && (tC <= 150.0)  // ④ 温度合法性
            let bar = kPa / 100.0
            let temp = tempValid ? Int(tC.rounded(.toNearestOrAwayFromZero)) : -99
            let vary = Array((m + 8)...(m + 17))
            return (bar, temp, vary)
        }
        if let r = parseStrict(0) { return r }
        if let r = (1..<n).first(where: { $0 + 18 <= n && d[$0] == 0x00 && d[$0 + 1] == 0x01 })
            .flatMap({ parseStrict($0) }) { return r }
        // B. 其他厂家自定义格式：启发式兜底
        for off in stride(from: 0, through: 2, by: 2) {
            if n >= off + 7 {
                let v = Double(d[off + 1]) / 10.0
                let t = Int(Int8(bitPattern: d[off + 2]))
                if v > 1.0 && v <= 3.7 && t > -30 && t < 90 {
                    let raw = rd16be(off + 3)
                    let cands = [Double(raw) / 10000.0, Double(raw) / 1000.0,
                                 (Double(raw) / 10.0) / 14.5038, Double(raw) / 100.0]
                    for b in cands where plausible(b, t) { return (b, t, Array((off + 1)...(off + 4))) }
                }
            }
            if n >= off + 6 {
                let v = Double(d[off]) / 10.0
                let t = Int(Int8(bitPattern: d[off + 1]))
                if v > 1.0 && v <= 3.7 && t > -30 && t < 90 {
                    let raw = rd16be(off + 2)
                    let cands = [Double(raw) / 10000.0, Double(raw) / 1000.0,
                                 (Double(raw) / 10.0) / 14.5038, Double(raw) / 100.0]
                    for b in cands where plausible(b, t) { return (b, t, Array(off...(off + 3))) }
                }
            }
        }
        return nil
    }
}
