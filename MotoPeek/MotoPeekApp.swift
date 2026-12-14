import SwiftUI

@main
struct MotoPeekApp: App {
    @StateObject private var ble = BleLink.shared
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(ble)
        }
    }
}
