import SwiftUI
import CoreLocation
import ObjectiveC
// 高德地图符号全部经 Objective-C 桥接头暴露（见 MotoPeek-Bridging-Header.h）。
// 不 import MAMapKit module：老版 MotoNav 已验证——import module 会把 addOverlay 等
// 旧 API 改名为 add(_:)，导致编译失败；走桥接头则用稳定的 ObjC 方法名。

/// App 内嵌高德地图：显示当前位置、规划路线折线、目的地大头针。
/// 只在填了高德 Key 后可用；没 Key 时上层显示占位提示，不创建地图。
struct AmapMapView: UIViewRepresentable {
    @ObservedObject var router: RoutePlanner

    func makeUIView(context: Context) -> MAMapView {
        let m = MAMapView(frame: .zero)
        m.mapType = .standardNight
        m.showsUserLocation = true
        m.isZoomEnabled = true
        m.isScrollEnabled = true
        m.isRotateEnabled = false
        m.showsCompass = false
        m.delegate = context.coordinator.asDelegate
        m.zoomLevel = 14
        return m
    }

    func updateUIView(_ m: MAMapView, context: Context) {
        // 内容没变就不重画
        let key = router.mapCoords.map { "\($0.latitude),\($0.longitude)" }.joined(separator: ",")
            + "|\(router.destCoord.map { "\($0.latitude),\($0.longitude)" } ?? "")"
        if context.coordinator.key == key { return }
        context.coordinator.key = key

        if let old = m.overlays { m.removeOverlays(old) }
        let oldPins = (m.annotations ?? []).compactMap { $0 as? MAPointAnnotation }
        if !oldPins.isEmpty { m.removeAnnotations(oldPins) }

        // 路线折线（走桥接头老 API：复数 addOverlays）
        var lines: [MAPolyline] = []
        if router.mapCoords.count >= 2 {
            var c = router.mapCoords
            if let l = MAPolyline(coordinates: &c, count: UInt(c.count)) { lines.append(l) }
        }
        if !lines.isEmpty {
            m.addOverlays(lines)
            m.showOverlays(lines, edgePadding: UIEdgeInsets(top: 30, left: 30, bottom: 30, right: 30), animated: false)
        } else if let c = router.myCoord {
            m.setCenter(c, animated: false)
        }

        // 目的地红色大头针（复数 addAnnotations）
        var pins: [MAPointAnnotation] = []
        if let d = router.destCoord {
            let a = MAPointAnnotation(); a.coordinate = d; a.title = "目的地"; pins.append(a)
        }
        if !pins.isEmpty { m.addAnnotations(pins) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var key = ""
        var asDelegate: MAMapViewDelegate? {
            class_addProtocol(Coordinator.self, MAMapViewDelegate.self)
            return (self as AnyObject) as? MAMapViewDelegate
        }
        /// 大头针：目的地红色大头针；自己的位置用地图默认蓝点
        @objc(mapView:viewForAnnotation:)
        func annotationView(_ m: MAMapView, annotation: MAAnnotation) -> MAAnnotationView? {
            guard let a = annotation as? MAPointAnnotation else { return nil }
            let id = "pin"
            let v = (m.dequeueReusableAnnotationView(withIdentifier: id) as? MAPinAnnotationView)
                ?? MAPinAnnotationView(annotation: a, reuseIdentifier: id)
            v?.annotation = a
            v?.pinColor = .red
            v?.canShowCallout = false
            return v
        }
        /// 路线折线：马里奥紫粉风格
        @objc(mapView:rendererForOverlay:)
        func renderer(_ m: MAMapView, overlay: MAOverlay) -> MAOverlayRenderer? {
            guard let pl = overlay as? MAPolyline, let r = MAPolylineRenderer(polyline: pl) else { return nil }
            r.lineJoinType = kMALineJoinRound
            r.lineCapType = kMALineCapRound
            r.strokeColor = UIColor(red: 1, green: 0.31, blue: 0.71, alpha: 1)
            r.lineWidth = 7
            return r
        }
    }
}
