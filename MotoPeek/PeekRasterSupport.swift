import Foundation

// ============================================================================
// 光栅链路适配层：MotoNav 的 AmapSdkRaster / AmapCaptureHost 是从完整 App 里
// 原样搬过来的，算法必须与官方 App 逐字节一致；这里只补齐它们引用的少数基础设施，
// 用 Peek 自己的最小实现替代，不把 Nav 的 Settings / BleLink / 诊断中心搬进来。
// ============================================================================

/// Nav 用这个做时序诊断，Peek 不导出诊断文件，保留空实现即可（不改变算法分支）。
enum MapPipelineTrace {
    static func event(_ name: String, _ fields: [String: Any] = [:]) {}
}

/// Nav 用这个导出地图取样对照 PNG，Peek 不需要。
final class MapSampleReport {
    static let shared = MapSampleReport()
    private init() {}
    func capture(raw: [UInt32], indices: [UInt8], palette: [Int]? = nil,
                 packet: Data, w: Int, h: Int, style: Int) {}
}

/// TextImage.render 在传 byteLimit 时按字节预算限宽；Peek 的 send 路径不传，保留等价实现。
enum TextBitmapBudget {
    static func bytes(maxWrite: Int) -> Int { min(8192, max(0, min(500, maxWrite) - 10) * 32) }
    static func width(maximum: Int, height: Int, bytes: Int) -> Int {
        guard maximum > 0, height > 0, bytes > 0 else { return 0 }
        return min(maximum, (bytes / height) * 2)
    }
}

/// AmapSdkRaster.build 只用它当缓存键（中心米制坐标），不需要 Nav 的路线规划算法。
enum RouteMapPlan {
    struct Node { let x: Double, y: Double, distance: Double }
}

/// 内存版建筑瓦片缓存：替代 Nav 的磁盘 catalog。
/// 键 = 坐标系 / 数据源 / 块中心；值 = 4 个 300×300 楼块掩码 + 已合成的光栅包。
/// 这样罪恶都市的 4 块建筑瓦片只需截一次，回到同一区域可以直接命中。
final class RouteMapCache {
    static let shared = RouteMapCache()
    private struct Item {
        var patches: [Int: Data] = [:]
        var coverage = BuildingCoverage()
        var update: BuildingUpdate?
    }
    private let lock = NSLock()
    private var items: [String: Item] = [:]
    private init() {}

    private func key(_ f: MapGeo.Frame, _ source: Int, _ node: RouteMapPlan.Node) -> String {
        "\(f.id)/\(source)/\(Int(node.x.rounded()))/\(Int(node.y.rounded()))"
    }

    func buildingUpdate(frame f: MapGeo.Frame, source: Int, node: RouteMapPlan.Node,
                        style: Int) -> BuildingUpdate? {
        lock.lock(); defer { lock.unlock() }
        return items[key(f, source, node)]?.update
    }

    func buildingCheckpoint(frame f: MapGeo.Frame, source: Int,
                            node: RouteMapPlan.Node) -> BuildingCheckpoint {
        lock.lock(); defer { lock.unlock() }
        let item = items[key(f, source, node)] ?? Item()
        var coverage = item.coverage
        coverage.checkedMask = 0
        for index in item.patches.keys where (0..<4).contains(index) {
            coverage.checkedMask |= UInt8(1 << index)
        }
        return BuildingCheckpoint(coverage: coverage, patches: item.patches)
    }

    func storeBuildingPatch(_ patch: Data, index: Int, frame f: MapGeo.Frame,
                            source: Int, node: RouteMapPlan.Node) throws {
        lock.lock(); defer { lock.unlock() }
        let k = key(f, source, node)
        var item = items[k] ?? Item()
        item.patches[index] = patch
        item.coverage.checkedMask |= UInt8(1 << index)
        items[k] = item
    }

    func storeBuildingUpdate(_ update: BuildingUpdate, frame f: MapGeo.Frame,
                             source: Int, node: RouteMapPlan.Node) throws {
        lock.lock(); defer { lock.unlock() }
        let k = key(f, source, node)
        var item = items[k] ?? Item()
        item.update = update
        item.coverage = update.coverage
        items[k] = item
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        items.removeAll()
    }
}
