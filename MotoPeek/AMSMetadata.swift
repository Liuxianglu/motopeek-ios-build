import Foundation

/// 圆屏经 BLE TX 回传的 AMS 元数据（二进制 A6 帧）。
/// 帧头：A6, generation LE32, revision LE16, field, part, count, partial flag, UTF-8 载荷。
/// 字段 0–6：标题、歌手、专辑、时长、PlaybackInfo、播放器名、服务状态。
struct AMSMetadata {
    struct Value { var text = ""; var partial = false; var revision: UInt16 = 0 }
    private struct Assembly { var revision: UInt16; var partial: Bool; var parts: [Data?] }
    private(set) var generation: UInt32?
    private(set) var values = Array(repeating: Value(), count: 7)
    private var assemblies: [Int: Assembly] = [:]

    var ready: Bool { values[6].text == "READY" }
    var title: String { values[0].text }
    var artist: String { values[1].text }
    var album: String { values[2].text }
    var player: String { values[5].text }

    /// PlaybackInfo: "state,rate,elapsed"（AMS state 1 = 播放中）
    var playing: Bool? {
        let parts = values[4].text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3, let state = Int(parts[0]), (0...3).contains(state),
              let rate = Double(parts[1]), rate.isFinite,
              let elapsed = Double(parts[2]), elapsed.isFinite, elapsed >= 0 else { return nil }
        return state == 1
    }
    /// 由 AMS PlaybackInfo 推出的当前进度（秒）
    var elapsed: Double? {
        let parts = values[4].text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3, let rate = Double(parts[1]), let e = Double(parts[2]) else { return nil }
        return e
    }
    var duration: Double? {
        guard let v = Double(values[3].text), v.isFinite, v >= 0 else { return nil }
        return v
    }
    var summary: String {
        guard ready else {
            return values[6].text == "SEARCHING" ? "正在读取 iPhone 正在播放…" : "iPhone 暂未提供歌曲信息"
        }
        guard !title.isEmpty else { return "AMS 已连接，请先在网易云播放歌曲" }
        return [title + (values[0].partial ? "…" : ""), artist, player]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    mutating func reset() { self = AMSMetadata() }

    /// 收到完整字段时返回 true；分片未齐/乱序返回 false。
    mutating func receive(_ data: Data) -> Bool {
        let b = [UInt8](data)
        guard b.count >= 11, b[0] == 0xa6, b[7] < 7, b[9] > 0, b[9] <= 128,
              b[8] < b[9], b[10] <= 1 else { return false }
        let incoming = (0..<4).reduce(UInt32(0)) { $0 | (UInt32(b[1 + $1]) << (8 * $1)) }
        let revision = UInt16(b[5]) | UInt16(b[6]) << 8
        guard revision != 0 else { return false }
        var changed = false
        if generation != incoming {
            // 圆屏每次开机 generation 都从 1 重新计数；App 若常驻（没被杀掉），
            // 之前保存的 generation 会更大。旧逻辑把"变小"一律当过期帧丢弃，
            // 导致「先开音乐→再开App→最后开机圆屏」时全部 A6 帧被过滤：
            // 歌名停在旧值、封面永不推送，点重新拉取（#AMS? 重发同 generation）也没用。
            // 正确做法：generation 任何变化都视为一次新的 AMS 会话，整包重置后重新接收。
            reset(); generation = incoming; changed = true
        }
        let field = Int(b[7]), index = Int(b[8]), count = Int(b[9]), partial = b[10] == 1
        let old = values[field].revision
        guard old == 0 || Int16(bitPattern: revision &- old) > 0 else { return changed }
        if let pending = assemblies[field], pending.revision != revision,
           Int16(bitPattern: revision &- pending.revision) <= 0 { return changed }
        var assembly = assemblies[field].flatMap({ $0.revision == revision ? $0 : nil })
            ?? Assembly(revision: revision, partial: partial, parts: Array(repeating: nil, count: count))
        guard assembly.parts.count == count, assembly.partial == partial else { assemblies[field] = nil; return changed }
        let payload = Data(b.dropFirst(11))
        if let previous = assembly.parts[index], previous != payload { assemblies[field] = nil; return changed }
        assembly.parts[index] = payload
        guard assembly.parts.compactMap({ $0 }).reduce(0, { $0 + $1.count }) <= 512 else { assemblies[field] = nil; return changed }
        assemblies[field] = assembly
        guard assembly.parts.allSatisfy({ $0 != nil }) else { return changed }
        let complete = assembly.parts.reduce(into: Data()) { $0.append($1!) }
        assemblies[field] = nil
        guard let text = String(data: complete, encoding: .utf8) else { return changed }
        values[field] = Value(text: text, partial: partial, revision: revision)
        return true
    }
}
