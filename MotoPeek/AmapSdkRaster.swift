import Foundation

/// Serial leases prevent foreground and route-prefetch jobs changing the same screenshot camera.
enum AmapSdkRaster {
    private static let lease = NSLock()
    static func build(_ f: MapGeo.Frame, cx: Double, cy: Double, includeBuildings: Bool,
                      shouldCancel: @escaping () -> Bool, onBaseReady: ((Data) -> Void)? = nil, onBuildingStatus: ((String) -> Void)? = nil, satellite: Bool = false, style: Int = 1, preparedBase:Data? = nil, buildingView: BuildingView? = nil, onBuildingReady: ((BuildingUpdate) -> Void)? = nil, shouldYield: (() -> Bool)? = nil, cache: RouteMapCache = .shared) throws -> RasterResult {
        precondition(!Thread.isMainThread)
        func check() throws { if shouldCancel() { throw MapProcessingError.cancelled } }
        let job = Int.random(in: 1...Int(Int32.max))
        MapPipelineTrace.event("capture-start", ["job": job, "buildings": includeBuildings])
        func take(x: Int, y: Int, n: Int) throws -> [UInt32] {
            while !lease.try() { try check(); Thread.sleep(forTimeInterval: 0.1) }
            defer { lease.unlock() }
            try check()
            let started = Date()
            MapPipelineTrace.event("tile-start", ["job": job, "size": n])
            let box = CaptureResultBox(), sem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                if shouldCancel() { box.set(.failure(MapProcessingError.cancelled)); sem.signal(); return }
                AmapCaptureHost.shared.capture(f, x: x, y: y, size: n, satellite: satellite, style: style) { result in box.set(result); sem.signal() }
            }
            var elapsed = 0.0
            do {
                while sem.wait(timeout: .now() + 0.15) == .timedOut {
                    try check(); elapsed += 0.15
                    if elapsed > 45 { throw MapProcessingError.invalid("高德截图超时") }
                }
                try check()
                let shot = try box.get().get()
                let sampled = try AmapSampleGrid.sample(shot.pixels, withoutBuildings: shot.withoutBuildings,
                                                       width: shot.width, height: shot.height, left: shot.left,
                                                       top: shot.top, right: shot.right, bottom: shot.bottom,
                                                       north: shot.north, south: shot.south, size: n)
                MapPipelineTrace.event("tile-ready", ["job": job, "size": n, "seconds": Date().timeIntervalSince(started)])
                return sampled
            } catch {
                MapPipelineTrace.event("tile-failed", ["job": job, "size": n, "seconds": Date().timeIntervalSince(started), "error": error.localizedDescription])
                // v1.0.36：不再异步调用 AmapCaptureHost.shared.cancel()。旧任务被
                // workToken.cancel() 取消时，这条异步 cancel 常常排在新块 capture 之后执行，
                // 会把刚建立的新 pending 一起 finish 掉（换块截图又失败）。
                // 现在 AmapCaptureHost.capture 是抢占式的：新请求自己会终结旧 pending，
                // 旧任务的 snapshot 回调也会因 serial 变化被 guard 挡住，无需这里补刀。
                throw error
            }
        }
        let half = satellite ? 700.0 : 1200.0
        let n = satellite ? 400 : 1200, x = Int((cx - half).rounded()), y = Int((cy + half).rounded())
        let node = RouteMapPlan.Node(x: cx, y: cy, distance: 0)
        let cachedUpdate = includeBuildings && !satellite && AmapCapturePolicy.supportsBuildings(style)
            ? cache.buildingUpdate(frame:f,source:3,node:node,style:style) : nil
        try check()
        if let cached = cachedUpdate, cached.coverage.isComplete {
            MapPipelineTrace.event("buildings-cache-hit", ["job":job,"checked":cached.coverage.checkedMask,"bytes":cached.bytes.count])
            if cached.coverage.qualityVersion == FastBuildings.qualityVersion {
                onBaseReady?(MapDeliveryPolicy.compactBase(cached.bytes))
            }
            onBuildingReady?(cached)
            return RasterResult(bytes:cached.bytes,tiles:0,fromCache:1,coverage:cached.coverage)
        }
        let availableBase = preparedBase ?? cachedUpdate.flatMap {
            $0.coverage.qualityVersion == FastBuildings.qualityVersion ? MapDeliveryPolicy.compactBase($0.bytes) : nil
        }
        let roads:[UInt8],base:Data
        if includeBuildings,!satellite,AmapCapturePolicy.supportsBuildings(style),let cached=availableBase,
           RasterPacket.valid(cached,frame:f.id,x:x,y:y),!RasterPacket.isBuilding(cached),
           MapStyleTransfer.matches(cached,style:style),let decoded=RasterPacket.decode(cached) {
            roads=decoded;base=cached
        } else {
        let raw = try take(x: x, y: y, n: n)
        guard stride(from: 0, to: raw.count, by: 7).contains(where: { raw[$0] != raw[0] }) else { throw MapProcessingError.invalid("高德返回纯色底图") }
        if satellite { return try SatelliteRaster.encode(f,cx: cx,cy: cy,half: half,raw: raw,shouldCancel: shouldCancel) }
        // v1.0.34：原版(style 0) 不再走 MapStyles.original 的 16 色调色板。
        // 调色板包会让固件 rasHasPal=true，从而禁用伪 2.5D 楼块抬升（RM.extrude），
        // 圆屏只剩扁平色块 —— 用户反馈「原版俯仰角度不够、建筑不清晰」。
        // 改走与罪恶都市相同的分类底图，并在下方继续做建筑轮廓提取，产出 4..7 屋顶类别。
        if style == 5 {
            let minimal=MapStyles.minimal(raw,size:n)
            let packet = MapGeo.encodeRaster(frameId: f.id, x0: x, y0: y, w: n, h: n, mmPerPx: 2000, idx: minimal)
            MapSampleReport.shared.capture(raw:raw,indices:minimal,packet:packet,w:n,h:n,style:style)
            guard RasterPacket.valid(packet) else { throw MapProcessingError.invalid("黑白道路数据无效") }
            onBaseReady?(packet); return RasterResult(bytes: packet, tiles: 1, fromCache: 0)
        }
        roads=MapGeo.classifyAmapBase(raw,w:n,h:n,style:style)
        base=MapGeo.encodeRaster(frameId:f.id,x0:x,y0:y,w:n,h:n,mmPerPx:2000,idx:roads)
        MapSampleReport.shared.capture(raw:raw,indices:roads,packet:base,w:n,h:n,style:style)
        guard MapGeo.materialPixelCount(roads)>=MapGeo.minMaterialPixels(w:n,h:n) else {
            throw MapProcessingError.invalid("底图尚未准备完整，保留已有地图")
        }
        try check()
        guard RasterPacket.valid(base) else { throw MapProcessingError.invalid("高德普通底图编码不完整") }
        try check()
        }
        MapPipelineTrace.event("base-ready", ["job": job, "bytes": base.count])
        onBaseReady?(base)
        guard includeBuildings else { return RasterResult(bytes: base, tiles: 1, fromCache: 0) }
        onBuildingStatus?("正在从高德近景截图提取建筑轮廓…")
        var checkpoint = cache.buildingCheckpoint(frame: f, source: 3, node: node)
        var captures = 0
        var publishedFirst = false
        func current() -> BuildingUpdate {
            BuildingUpdate(bytes: FastBuildings.packet(base: base, patches: checkpoint.patches), coverage: checkpoint.coverage)
        }
        do {
            if checkpoint.patches.values.contains(where: { $0.contains(1) }) {
                let update = current()
                if RasterPacket.isBuilding(update.bytes) {
                    onBuildingReady?(update)
                    publishedFirst = true
                    MapPipelineTrace.event("buildings-cache-hit", ["job":job,"checked":update.coverage.checkedMask,"bytes":update.bytes.count])
                }
            }
            for index in FastBuildings.order(cx: cx, cy: cy, view: buildingView) {
                try check()
                if checkpoint.coverage.checkedMask & (1 << index) != 0 { continue }
                if shouldYield?() == true {
                    MapPipelineTrace.event("buildings-yield", ["job": job, "checked": checkpoint.coverage.checkedMask])
                    let update = current()
                    try cache.storeBuildingUpdate(update,frame:f,source:3,node:node)
                    return RasterResult(bytes: update.bytes, tiles: captures + 1, fromCache: 0, coverage: update.coverage)
                }
                let tile = try take(x: x + (index % 2) * 1200, y: y - (index / 2) * 1200, n: 600)
                captures += 1
                try check()
                let extractionStart = ProcessInfo.processInfo.systemUptime
                let patch = try FastBuildings.simplify(tile)
                MapPipelineTrace.event("building-patch-ready", ["job":job,"index":index,"seconds":ProcessInfo.processInfo.systemUptime-extractionStart])
                try cache.storeBuildingPatch(patch, index: index, frame: f, source: 3, node: node)
                checkpoint = cache.buildingCheckpoint(frame: f, source: 3, node: node)
                if !publishedFirst && !checkpoint.coverage.isComplete && patch.contains(1) {
                    let update = current()
                    if RasterPacket.isBuilding(update.bytes) {
                        try cache.storeBuildingUpdate(update, frame: f, source: 3, node: node)
                        try check()
                        onBuildingReady?(update)
                        publishedFirst = true
                        MapPipelineTrace.event("buildings-first-ready", ["job": job, "bytes": update.bytes.count])
                    }
                }
            }
            try check()
            let update = current()
            try cache.storeBuildingUpdate(update, frame: f, source: 3, node: node)
            try check()
            onBuildingReady?(update)
            MapPipelineTrace.event("buildings-full-ready", ["job": job, "bytes": update.bytes.count])
            return RasterResult(bytes: update.bytes, tiles: captures + 1, fromCache: 0, coverage: update.coverage)
        } catch MapProcessingError.cancelled {
            MapPipelineTrace.event("buildings-cancel", ["job": job])
            throw MapProcessingError.cancelled
        } catch {
            onBuildingStatus?("建筑提取未完成：\(error.localizedDescription)")
            let update = current()
            try? cache.storeBuildingUpdate(update,frame:f,source:3,node:node)
            return RasterResult(bytes: update.bytes, tiles: captures + 1, fromCache: 0, coverage: update.coverage)
        }
    }
}

private final class CaptureResultBox {
    private let lock = NSLock()
    private var result: Result<AmapCaptureHost.Shot, Error>?
    func set(_ value: Result<AmapCaptureHost.Shot, Error>) { lock.lock(); result = value; lock.unlock() }
    func get() -> Result<AmapCaptureHost.Shot, Error> {
        lock.lock(); defer { lock.unlock() }
        return result ?? .failure(MapProcessingError.invalid("高德截图未完成"))
    }
}
