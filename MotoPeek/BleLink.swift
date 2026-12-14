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
    private var pending: [Data] = []
    private var sending = false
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
            status = "搜索 MotoPeek…"
            c.scanForPeripherals(withServices: [serviceUUID],
                                 options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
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
        clockTimer?.invalidate()
        c.scanForPeripherals(withServices: [serviceUUID],
                             options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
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
        connected = rxChar != nil
        status = connected ? "已连接 MotoPeek" : "特征未找到"
        if connected {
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
        onNotify?(s)
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) {
        sending = false
        pump()
    }

    // MARK: - 发送
    private func pump() {
        guard connected, let ch = rxChar, !sending, !pending.isEmpty else { return }
        let d = pending.removeFirst()
        sending = true
        peripheral?.writeValue(d, for: ch, type: .writeWithoutResponse)
    }

    func send(_ text: String) {
        guard connected else { note("未连接，丢弃: \(text)"); return }
        pending.append((text + "\n").data(using: .utf8)!)
        pump()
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
        while off < total {
            let n = min(chunk, total - off)
            var p = Data([0x56, UInt8(off & 0xff), UInt8(off >> 8),
                          UInt8(n & 0xff), UInt8(n >> 8)])
            p.append(contentsOf: pixels[off * 2..<(off + n) * 2])
            pending.append(p)
            off += n
        }
        note("封面已排队 \(total / chunk) 包")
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
