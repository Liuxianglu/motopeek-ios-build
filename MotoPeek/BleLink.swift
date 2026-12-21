import Foundation
import CoreBluetooth
import UIKit

/// MotoPeek 圆屏蓝牙链路（Nordic UART，NavBase 协议）。
/// 手机 → 圆屏：文字命令 + 'M' 大块数据（type=2 路线 / type=3 光栅）+ 'B' 文字位图
/// 圆屏 → 手机：K,type,id / N,type,id 回执、T,M,P / T,TPMS,ALERT 等
/// 注意：NavBase 没有 'V' 封面包分支，发过去会被当成文本方向串误解析，已停用。
final class BleLink: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = BleLink()

    private let serviceUUID = CBUUID(string: "6e400001-b5a3-f393-e0a9-e50e24dcca9e")
    private let rxUUID = CBUUID(string: "6e400002-b5a3-f393-e0a9-e50e24dcca9e")
    private let txUUID = CBUUID(string: "6e400003-b5a3-f393-e0a9-e50e24dcca9e")

    @Published private(set) var status = "初始化"
    @Published private(set) var connected = false
    @Published private(set) var log: [String] = []
    var onNotify: ((String) -> Void)?
    var onAmsFrame: ((Data) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var pending: [Data] = []          // 命令队列（导航等优先命令）
    private var routePending: [Data] = []     // 'M' type=2 真实路线（短，优先于光栅）
    private var mapPending: [Data] = []       // 'M' type=3 光栅底图
    private var imagePending: [Data] = []     // 'B' 文字位图：低于命令/地图，不许挤占 #p
    private var coverPending: [Data] = []     // 预留低优先级队列
    private var sending = false
    private var sendTimeout: Timer?           // 防止 peripheralIsReady 回调丢失导致永久卡死
    private var clockTimer: Timer?
    private var maxWrite = 180                // 协商后的单次 ATT 写上限（≤500，固件 RXQ_MAX=512）
    private var bulkWindowAt = Date.distantPast
    private var bulkWrites = 0
    private var pumpScheduled = false
    /// 同 MotoNav BleBulkWriteQueue：换批时只作废同类型旧 id 的分片，
    /// 不再把整条待发队列清空（否则在途旧包与半截新包会混到固件解码器里）。
    private var lastBulkId: [Int: Int] = [:]

    /// 同 MotoNav BleLink.bulkPending：还有大块地图/路线分片在排队或在途。
    /// MapFeeder 靠它判断"上一批还没发完，别再重发整块光栅"，这是导航顺滑的关键。
    var bulkPending: Bool { !routePending.isEmpty || !mapPending.isEmpty }
    func bulkPending(type: Int, id: Int) -> Bool {
        let q = type == 2 ? routePending : mapPending
        let b = UInt8(id & 0xFF)
        return q.contains { $0.count > 2 && $0[2] == b }
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    private func note(_ s: String) {
        DispatchQueue.main.async {
            self.log.insert(s, at: 0)
            if self.log.count > 60 { self.log.removeLast() }
        }
    }

    // MARK: - CBCentralManagerDelegate
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            // 圆屏可能已被系统作为 HID 设备连接（系统蓝牙显示已连接），此时不再广播，
            // 单靠扫描找不到。先取回系统已连接的外设直接连上，找不到再扫描。
            let connected = c.retrieveConnectedPeripherals(withServices: [serviceUUID])
            if let p = connected.first {
                status = "连接中…"
                peripheral = p
                p.delegate = self
                c.connect(p, options: nil)
                note("恢复系统已连接的外设")
            } else {
                status = "搜索 MotoPeek…"
                c.scanForPeripherals(withServices: [serviceUUID],
                                     options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            }
        case .poweredOff: status = "蓝牙已关闭"
        case .unauthorized: status = "未授权蓝牙权限"
        default: status = "蓝牙不可用"
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard peripheral == nil else { return }
        peripheral = p
        status = "连接中…"
        c.stopScan()
        c.connect(p, options: nil)
        note("发现 \(p.name ?? "MotoPeek")")
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.delegate = self
        p.discoverServices([serviceUUID])
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        connected = false
        status = "已断开，重新搜索…"
        rxChar = nil
        peripheral = nil
        // 断线时清空发送状态：否则残留 sending=true 会让重连后所有命令卡死
        clearSendTimeout()
        sending = false
        pending.removeAll()
        routePending.removeAll()
        mapPending.removeAll()
        imagePending.removeAll()
        coverPending.removeAll()
        lastBulkId.removeAll()
        clockTimer?.invalidate()
        // 重连同样先查系统已连接设备，避免 HID 已连接导致扫描不到
        let connected = c.retrieveConnectedPeripherals(withServices: [serviceUUID])
        if let restored = connected.first {
            peripheral = restored
            restored.delegate = self
            c.connect(restored, options: nil)
        } else {
            c.scanForPeripherals(withServices: [serviceUUID],
                                 options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        peripheral = nil
        status = "连接失败，重新搜索…"
        c.scanForPeripherals(withServices: [serviceUUID], options: nil)
    }

    // MARK: - CBPeripheralDelegate
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = p.services?.first(where: { $0.uuid == serviceUUID }) else { return }
        p.discoverCharacteristics([rxUUID, txUUID], for: svc)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor svc: CBService, error: Error?) {
        for ch in svc.characteristics ?? [] {
            if ch.uuid == rxUUID { rxChar = ch }
            if ch.uuid == txUUID { p.setNotifyValue(true, for: ch) }
        }
        connected = rxChar != nil && p.state == .connected
        status = connected ? "已连接 MotoPeek" : "特征未找到"
        if connected {
            // NavBase 固件 setMTU(517)，iOS 侧协商后通常可写到 500 字节
            maxWrite = min(p.maximumWriteValueLength(for: .withoutResponse),
                           p.maximumWriteValueLength(for: .withResponse), 500)
            sending = false
            // v1.0.38：时间优先发，且首连后短间隔补发多次。刷完固件第一次开机时
            // 固件 BLE RX / 开机动画尚未完全就绪，只发一次 #TIME 很容易丢，
            // 之后要等 60s 定时才补 —— 用户反馈「要再开关机一次时间才显示」。
            // 现在 0 / 0.6s / 2s 各发一次，并把定时同步缩到 30s。
            syncClock()
            ScreenSettings.shared.pushAll()      // 主题 / 夜间 / 预判 / 清爽
            MapFeeder.shared.resendAll()         // 圆屏可能重启过：光栅与路线补发
            pump()
            for delay in [0.6, 2.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.syncClock()
                }
            }
            clockTimer?.invalidate()
            clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                self?.syncClock()
            }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard ch.uuid == txUUID, let d = ch.value, !d.isEmpty else { return }
        // 圆屏 AMS 元数据用 0xA6 二进制帧，其余为文本命令/回执
        if d.first == 0xA6 {
            onAmsFrame?(d)
            return
        }
        guard let raw = String(data: d, encoding: .utf8) else { return }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        note("← \(s)")
        // "K,type,id" 收齐且解码完成；"N,3,id" 解码失败要求整包重发
        if s.hasPrefix("K,") || s.hasPrefix("N,") {
            let f = s.split(separator: ",")
            if f.count >= 3, let type = Int(f[1]), let id = Int(f[2]) {
                let ok = s.hasPrefix("K,")
                DispatchQueue.main.async { MapFeeder.shared.onAck(type: type, id: id, ok: ok) }
            }
        }
        onNotify?(s)
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        guard p === peripheral else { return }
        clearSendTimeout()
        sending = false
        pump()
    }

    // MARK: - 发送
    // 关键：CoreBluetooth 只有在 canSendWriteWithoutResponse 为 false（内部缓冲满）时
    // 才会回调 peripheralIsReady。若缓冲一直有空间，该回调永远不来，原实现会把
    // sending 永久卡在 true，导致除第一条外的所有命令（尤其导航）永远发不出去。
    private func pump() {
        guard connected, let ch = rxChar, let p = peripheral, !sending else { return }
        // 优先级：导航命令 > 真实路线 > 光栅底图 > 文字位图 > 封面
        // 与 MotoNav 的 BleOutboundPriority 一致：#p/#e/方向串永远排在最前，
        // 文字位图不再塞进命令队列挡住下一帧 #p（车标就不会"隔几秒挪一下"）。
        // 同时记住这条包来自哪个队列：缓冲满时要退回原队列队首，不能被塞进命令队列。
        let d: Data
        let source: Int   // 0=pending 1=routePending 2=mapPending 3=imagePending 4=coverPending
        if !pending.isEmpty { d = pending.removeFirst(); source = 0 }
        else if !routePending.isEmpty { d = routePending.removeFirst(); source = 1 }
        else if !mapPending.isEmpty { d = mapPending.removeFirst(); source = 2 }
        else if !imagePending.isEmpty { d = imagePending.removeFirst(); source = 3 }
        else if !coverPending.isEmpty { d = coverPending.removeFirst(); source = 4 }
        else { return }

        // bulk 限速：固件 RX 环形队列只有 48 槽，CoreBluetooth 的背压保护不到显示端。
        // 最多 6 包 / 20ms，命令队列不受此限（永远不能被光栅饿死）。
        if source != 0, p.canSendWriteWithoutResponse {
            let now = Date()
            if now.timeIntervalSince(bulkWindowAt) >= 0.02 { bulkWindowAt = now; bulkWrites = 0 }
            if bulkWrites >= 6 {
                requeue(d, source)
                schedulePump()
                return
            }
            bulkWrites += 1
        }

        if p.canSendWriteWithoutResponse {
            // 缓冲有空间，直接写。写完是否置 sending 取决于此刻缓冲是否已满：
            // 若仍可写，保持 sending=false 让后续命令连续发出，不等待不会来的回调。
            p.writeValue(d, for: ch, type: .withoutResponse)
            if p.canSendWriteWithoutResponse {
                sending = false
            } else {
                sending = true
                armSendTimeout()
            }
        } else {
            // 缓冲满：退回原队列队首，保持既定优先级归属，等 peripheralIsReady 再发
            requeue(d, source)
            sending = true
            armSendTimeout()
        }
    }

    private func requeue(_ d: Data, _ source: Int) {
        switch source {
        case 1: routePending.insert(d, at: 0)
        case 2: mapPending.insert(d, at: 0)
        case 3: imagePending.insert(d, at: 0)
        case 4: coverPending.insert(d, at: 0)
        default: pending.insert(d, at: 0)
        }
    }

    private func schedulePump() {
        guard !pumpScheduled else { return }
        pumpScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.pumpScheduled = false
            self?.pump()
        }
    }

    private func armSendTimeout() {
        clearSendTimeout()
        sendTimeout = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            // 回调丢失兜底：强制放行，避免队列永久死锁
            self.sending = false
            self.pump()
        }
    }
    private func clearSendTimeout() {
        sendTimeout?.invalidate()
        sendTimeout = nil
    }

    @discardableResult
    func send(_ text: String) -> Bool {
        guard connected, rxChar != nil else {
            note("未连接，丢弃: \(text)")
            return false
        }
        pending.append((text + "\n").data(using: .utf8)!)
        pump()
        return true
    }

    /// Peek 主页时钟：#TIME,HH:mm,yyyy-MM-dd（NavBase 的 epoch 格式会被 Peek 误显示）
    func syncClock() {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"; let t = f.string(from: Date())
        f.dateFormat = "yyyy-MM-dd"; let d = f.string(from: Date())
        send("#TIME,\(t),\(d)")
    }

    /// 200×200 RGB565 专辑封面，分块 'V' 包推送（Peek 音乐页原协议）
    func sendCover(_ image: UIImage) {
        let size = 200
        guard let cg = rgbBitmap(image, size: size) else { note("封面转换失败"); return }
        let total = size * size
        var pixels = [UInt8]()
        pixels.reserveCapacity(total * 2)
        for i in 0..<total {
            let r = cg[i * 4], g = cg[i * 4 + 1], b = cg[i * 4 + 2]
            let v = UInt16((UInt16(r) >> 3) << 11 | (UInt16(g) >> 2) << 5 | (UInt16(b) >> 3))
            pixels.append(UInt8(v & 0xff))
            pixels.append(UInt8(v >> 8))
        }
        let chunk = 100
        var off = 0
        var coverChunks: [Data] = []
        while off < total {
            let n = min(chunk, total - off)
            var p = Data([0x56, UInt8(off & 0xff), UInt8(off >> 8), UInt8(n & 0xff), UInt8(n >> 8)])
            p.append(contentsOf: pixels[off * 2..<(off + n) * 2])
            coverChunks.append(p)
            off += n
        }
        coverPending = coverChunks
        note("封面已排队 \(coverChunks.count) 包")
        pump()
    }

    private func rgbBitmap(_ image: UIImage, size: Int) -> [UInt8]? {
        guard let cgImage = image.cgImage else { return nil }
        var out = [UInt8](repeating: 0, count: size * size * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &out, width: size, height: size,
                                  bitsPerComponent: 8, bytesPerRow: size * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
        return out
    }

    /// 'M' 大块数据：15 字节头 'M',type,id,parts(2),seq(2),total(4),off(4) + 数据。
    /// type=2 路线 / type=3 光栅；同类型旧批直接作废，导航文字命令始终优先。
    func sendBulk(type: Int, id: Int, data: Data) {
        guard connected, rxChar != nil else { note("未连接，丢弃 bulk type=\(type)"); return }
        let payload = maxWrite - 15
        guard payload >= 100, !data.isEmpty else { note("ATT 写上限过小，丢弃 bulk"); return }
        let total = data.count
        let parts = (total + payload - 1) / payload
        guard parts <= 4000 else { note("bulk 分片过多，丢弃"); return }
        var packets: [Data] = []
        packets.reserveCapacity(parts)
        for p in 0..<parts {
            let off = p * payload
            let len = min(payload, total - off)
            var pkt = Data([0x4D, UInt8(type), UInt8(id & 0xFF),
                            UInt8(parts & 0xFF), UInt8((parts >> 8) & 0xFF),
                            UInt8(p & 0xFF), UInt8((p >> 8) & 0xFF),
                            UInt8(total & 0xFF), UInt8((total >> 8) & 0xFF),
                            UInt8((total >> 16) & 0xFF), UInt8((total >> 24) & 0xFF),
                            UInt8(off & 0xFF), UInt8((off >> 8) & 0xFF),
                            UInt8((off >> 16) & 0xFF), UInt8((off >> 24) & 0xFF)])
            pkt.append(data.subdata(in: off..<(off + len)))
            packets.append(pkt)
        }
        // 只丢弃同类型上一批的残留分片；不同类型（路线/底图）互不影响。
        if let old = lastBulkId[type] {
            let oldByte = UInt8(old & 0xFF)
            if type == 2 {
                routePending.removeAll { $0.count > 2 && $0[2] == oldByte }
            } else {
                mapPending.removeAll { $0.count > 2 && $0[2] == oldByte }
            }
        }
        lastBulkId[type] = id
        if type == 2 { routePending.append(contentsOf: packets) } else { mapPending.append(contentsOf: packets) }
        note("bulk type=\(type) #\(id) 已排队 \(parts) 包 / \(total / 1024) KB")
        pump()
    }

    /// 'B' 文字位图（NavBase 大箭头页的 slot 0 路名 / slot 1 底部信息）
    func sendImage(slot: Int, w: Int, h: Int, data: Data) {
        guard connected, rxChar != nil, (0..<13).contains(slot) else { return }
        let payload = max(16, maxWrite - 10)
        var packets: [Data] = []
        if w == 0 || h == 0 || data.isEmpty {
            packets.append(Data([0x42, UInt8(slot), UInt8(nextImageId(slot)), 0, 1, 0, 0, 0, 0, 0]))
        } else {
            let id = nextImageId(slot)
            let parts = (data.count + payload - 1) / payload
            guard parts <= 32 else { return }
            for p in 0..<parts {
                let off = p * payload
                let len = min(payload, data.count - off)
                var pkt = Data([0x42, UInt8(slot), UInt8(id), UInt8(p), UInt8(parts),
                                UInt8(w & 0xFF), UInt8((w >> 8) & 0xFF), UInt8(h & 0xFF),
                                UInt8(off & 0xFF), UInt8((off >> 8) & 0xFF)])
                pkt.append(data.subdata(in: off..<(off + len)))
                packets.append(pkt)
            }
        }
        // 文字位图走独立低优先级队列：既不会被光栅堵死，也不挤占 #p 命令队列
        imagePending.append(contentsOf: packets)
        pump()
    }

    private var imageIds = [Int](repeating: 0, count: 13)
    private func nextImageId(_ slot: Int) -> Int {
        imageIds[slot] = (imageIds[slot] + 1) & 0xFF
        return imageIds[slot]
    }

}
