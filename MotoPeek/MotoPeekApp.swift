import SwiftUI
import AMapFoundationKit
import AMapNaviKit
import AMapSearchKit
// MAMapView 等地图符号由 Objective-C 桥接头暴露（见 MotoPeek-Bridging-Header.h），
// 不 import MAMapKit module，避免 addOverlay 等 API 被 Swift 改名。

/// 高德导航界面创建时会读 UIApplication.delegate.window 判断刘海屏；
/// SwiftUI 默认 AppDelegate 没有 window，会崩，所以补一个返回当前窗口的 AppDelegate。
final class AppDelegate: NSObject, UIApplicationDelegate {
    var window: UIWindow? {
        get {
            let wins = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
            return wins.first { $0.isKeyWindow } ?? wins.first
        }
        set {}
    }
}

@main
struct MotoPeekApp: App {
    @StateObject private var ble = BleLink.shared
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 高德隐私合规声明（用任何 SDK 功能前必须调用）
        AMapNaviManagerConfig.shared().updatePrivacyShow(.didShow, privacyInfo: .didContain)
        AMapNaviManagerConfig.shared().updatePrivacyAgree(.didAgree)
        AMapSearchAPI.updatePrivacyShow(.didShow, privacyInfo: .didContain)
        AMapSearchAPI.updatePrivacyAgree(.didAgree)
        MAMapView.updatePrivacyShow(.didShow, privacyInfo: .didContain)
        MAMapView.updatePrivacyAgree(.didAgree)
        AMapServices.shared().enableHTTPS = true
        // 用户填的 Key（没填是空的，导航页会提示去设置）
        let key = UserDefaults.standard.string(forKey: "motopeek.amapkey") ?? ""
        if !key.isEmpty { AMapServices.shared().apiKey = key }
    }

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(ble)
        }
    }
}
