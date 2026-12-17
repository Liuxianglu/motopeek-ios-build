import Foundation
import CoreBluetooth
import UIKit

/// MotoPeek 圆屏蓝牙链路（Nordic UART）。
/// 手机 → 圆屏：文字命令 + 'V' 开头二进制封面包
/// 圆屏 → 手机：T,M,P / T,M,N / T,M,T / T,M,V,n / T,TPMS,ALERT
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
    private var mapPending: [Data] = []       // 真实地图 bulk 包（中优先级：低于导航命令，高于封面）
    private var coverPending: [Data] = []     // 封面二进制包低优先级队列，避免饿死导航
    private var sending = false
    private var sendTimeout: Timer?           // 防止 peripheralIsReady 回调丢失导致永久卡死
    private var clockTimer: Timer?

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
        mapPending.removeAll()
        coverPending.removeAll()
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
            sending = false
            pump()
            syncClock()
            clockTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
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
        guard let s = String(data: d, encoding: .utf8) else { return }
        note("← \(s)")
        // 固件收齐真实地图 bulk 包后的回执：用于区分「已排队」与「圆屏已生效」
        if s.hasPrefix("K,1,") {
            DispatchQueue.main.async { MapFeeder.shared.confirmReceived() }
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
        // 优先发命令队列，其次地图包，最后封面包（封面永远不阻塞导航/地图）
        // 同时记住这条包来自哪个队列：缓冲满时要退回原队列队首，不能被塞进命令队列。
        let d: Data
        let source: Int   // 0=pending 1=mapPending 2=coverPending
        if !pending.isEmpty { d = pending.removeFirst(); source = 0 }
        else if !mapPending.isEmpty { d = mapPending.removeFirst(); source = 1 }
        else if !coverPending.isEmpty { d = coverPending.removeFirst(); source = 2 }
        else { return }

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
            switch source {
            case 1: mapPending.insert(d, at: 0)
            case 2: coverPending.insert(d, at: 0)
            default: pending.insert(d, at: 0)
            }
            sending = true
            armSendTimeout()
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

    func syncClock() {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"; let t = f.string(from: Date())
        f.dateFormat = "yyyy-MM-dd"; let d = f.string(from: Date())
        send("#TIME,\(t),\(d)")
    }

    /// 200×200 RGB565 专辑封面，分块 'V' 包推送（每包 100 像素）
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
            var p = Data([0x56, UInt8(off & 0xff), UInt8(off >> 8),
                          UInt8(n & 0xff), UInt8(n >> 8)])
            p.append(contentsOf: pixels[off * 2..<(off + n) * 2])
            coverChunks.append(p)
            off += n
        }
        // 封面包进低优先级队列，排在导航等命令之后，避免 400 包饿死导航
        coverPending = coverChunks
        note("封面已排队 \(coverChunks.count) 包")
        pump()
    }

    /// 真实地图 bulk 包（'M' 开头），整批替换地图队列；导航文字命令仍优先
    func sendMapBulk(_ packets: [[UInt8]]) {
        guard connected, rxChar != nil else { note("未连接，丢弃地图"); return }
        mapPending = packets.map { Data($0) }
        note("地图已排队 \(packets.count) 包")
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
}
