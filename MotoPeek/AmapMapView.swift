import SwiftUI
import CoreLocation
import ObjectiveC
#if canImport(MAMapKit)
import MAMapKit
#endif

/// App 内嵌高德地图：显示当前位置、规划路线折线、目的地大头针。
/// 只在填了高德 Key 后可用；没 Key 时上层显示占位提示，不创建地图。
struct AmapMapView: UIViewRepresentable {
    @ObservedObject var router: RoutePlanner

    func makeUIView(context: Context) -> MAMapView {
        let map = MAMapView(frame: .zero)
        map.showsUserLocation = true
        map.isRotateEnabled = false
        map.delegate = context.coordinator.asDelegate
        map.zoomLevel = 14
        return map
    }

    func updateUIView(_ map: MAMapView, context: Context) {
        // 内容没变就不重画
        let key = router.mapCoords.map { "\($0.latitude),\($0.longitude)" }.joined(separator: ",")
            + "|\(router.destCoord.map { "\($0.latitude),\($0.longitude)" } ?? "")"
        if context.coordinator.key == key { return }
        context.coordinator.key = key

        if let old = map.overlays { map.removeOverlays(old) }
        let oldPins = (map.annotations ?? []).compactMap { $0 as? MAPointAnnotation }
        if !oldPins.isEmpty { map.removeAnnotations(oldPins) }

        if router.mapCoords.count >= 2 {
            var c = router.mapCoords
            if let poly = MAPolyline(coordinates: &c, count: UInt(c.count)) {
                map.addOverlay(poly)
                map.showOverlays([poly], edgePadding: UIEdgeInsets(top: 30, left: 30, bottom: 30, right: 30), animated: false)
            }
        } else if let c = router.myCoord {
            map.setCenter(c, animated: false)
        }

        if let dest = router.destCoord {
            let pin = MAPointAnnotation()
            pin.coordinate = dest
            pin.title = "目的地"
            map.addAnnotation(pin)
        }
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
            guard annotation is MAPointAnnotation else { return nil }
            let id = "pin"
            let v = (m.dequeueReusableAnnotationView(withIdentifier: id) as? MAPinAnnotationView)
                ?? MAPinAnnotationView(annotation: annotation, reuseIdentifier: id)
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
