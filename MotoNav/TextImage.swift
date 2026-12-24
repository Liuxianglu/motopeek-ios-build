import UIKit

/// 版本：跟随 App 版本（见 Config.swift）
///
/// 把中文文字画成 4 位灰度小图片（16 级灰度，两个像素占一个字节，高 4 位是左边那个），发给圆屏显示。
/// 圆屏没有中文字库，用手机的字体画好再发过去（和安卓版格式一样）。
///
/// 画质要点（MotoPeek）：
/// 1. 超采样渲染：先按 `supersample` 倍分辨率画出文字，再用面积平均缩回逻辑尺寸。
///    小字号中文若直接 1x 绘制，笔画会被像素网格硬切成台阶；超采样后再降采样，
///    边缘能得到亚像素级的灰度过渡，圆屏上看起来是平滑抗锯齿而不是"像素字"。
/// 2. 有序抖动量化：8bit → 4bit 只有 16 级，直接量化会在大块笔画上出现色带。
///    加 4x4 Bayer 抖动把量化误差打散，边缘过渡更细腻。
/// 3. 输出格式（4bpp、高 4 位为左像素）与固件 `TextBitmaps.h` 完全一致，
///    图片尺寸也不变，所以 BLE 传输量不变、固件无需重新烧录。
enum TextImage {
    struct Img { let w: Int; let h: Int; let data: Data }

    /// 4x4 Bayer 有序抖动矩阵（归一化到 ±0.5 级）
    private static let bayer4: [Int] = [
         0,  8,  2, 10,
        12,  4, 14,  6,
         3, 11,  1,  9,
        15,  7, 13,  5,
    ]

    /// maxW：最大宽度（像素）；文字太长先缩小字号，还放不下就截断加省略号
    /// supersample：超采样倍数，1 = 关闭（退回旧行为）；2 = 推荐
    static func render(_ text: String, maxW: Int, size: CGFloat, minSize: CGFloat = 16,
                       byteLimit: Int? = nil, supersample: Int = 2) -> Img? {
        var t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        var fontSize = size
        func attrs(_ s: CGFloat) -> [NSAttributedString.Key: Any] {
            [.font: UIFont.boldSystemFont(ofSize: s), .foregroundColor: UIColor.white]
        }
        func width(_ s: String, _ fs: CGFloat) -> CGFloat { (s as NSString).size(withAttributes: attrs(fs)).width }
        func height(_ fs:CGFloat)->Int {min(60,max(1,Int(ceil(UIFont.boldSystemFont(ofSize:fs).lineHeight))))}
        func limit(_ fs:CGFloat)->Int {
            byteLimit.map{TextBitmapBudget.width(maximum:maxW,height:height(fs),bytes:$0)} ?? maxW
        }
        while width(t, fontSize) > CGFloat(limit(fontSize)) && fontSize > minSize { fontSize -= 1 }
        let allowed=limit(fontSize)
        guard allowed>0 else {return nil}
        if width(t, fontSize) > CGFloat(allowed) {
            while t.count > 1 && width(t + "…", fontSize) > CGFloat(allowed) { t.removeLast() }
            t += "…"
        }
        guard width(t,fontSize)<=CGFloat(allowed) else {return nil}
        let font = UIFont.boldSystemFont(ofSize: fontSize)
        let h = min(60, max(1, Int(ceil(font.lineHeight))))
        let w = min(allowed, max(1, Int(ceil(width(t, fontSize)))))

        let ss = max(1, min(4, supersample))
        // 高分辨率画布：高分辨率画文字，再面积平均降回逻辑尺寸。
        let hw = w * ss, hh = h * ss
        guard let ctx = CGContext(data: nil, width: hw, height: hh, bitsPerComponent: 8, bytesPerRow: hw,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: hw, height: hh))
        ctx.translateBy(x: 0, y: CGFloat(hh))            // UIKit 的坐标是从上往下
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        (t as NSString).draw(at: .zero, withAttributes: attrs(fontSize * CGFloat(ss)))
        UIGraphicsPopContext()
        guard let buf = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

        // 面积平均降采样（ss>1 时生效），得到带灰度过渡的逻辑像素
        var gray = [UInt8](repeating: 0, count: w * h)
        if ss == 1 {
            for y in 0..<h { for x in 0..<w { gray[y * w + x] = buf[y * w + x] } }
        } else {
            let area = Float(ss * ss)
            for y in 0..<h {
                for x in 0..<w {
                    var sum = 0
                    for dy in 0..<ss {
                        let row = (y * ss + dy) * hw
                        for dx in 0..<ss { sum += Int(buf[row + x * ss + dx]) }
                    }
                    gray[y * w + x] = UInt8(min(255, max(0, Int((Float(sum) / area).rounded()))))
                }
            }
        }

        // 8bit → 4bit 量化（带 Bayer 抖动，避免色带）
        let bpr = (w + 1) / 2
        var out = [UInt8](repeating: 0, count: bpr * h)
        for y in 0..<h {
            for x in 0..<w {
                let a = Int(gray[y * w + x])
                // 抖动量 ±0.5 级（1 级 = 255/15 ≈ 17）
                let d = (bayer4[(y & 3) * 4 + (x & 3)] - 7) * 1
                let nib = max(0, min(15, (a + d + 8) / 17))
                if nib == 0 { continue }
                let i = y * bpr + (x >> 1)
                out[i] |= (x & 1 == 0) ? UInt8(nib << 4) : UInt8(nib)
            }
        }
        return Img(w: w, h: h, data: Data(out))
    }

    /// 画好直接发到圆屏某一栏；文字为空就清掉那一栏
    static func send(slot: Int, _ text: String, maxW: Int, size: CGFloat, minSize: CGFloat) {
        if let img = render(text, maxW: maxW, size: size, minSize: minSize) {
            BleLink.shared.sendImage(slot: slot, w: img.w, h: img.h, data: img.data)
        } else {
            BleLink.shared.sendImage(slot: slot, w: 0, h: 0, data: Data())
        }
    }
}
