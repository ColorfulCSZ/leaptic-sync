import SwiftUI
import UIKit

// MARK: - 后台会话事件入口
// App 被后台上传事件拉起（进程已回收）时收下完成回调，交给 BackgroundTransfer 在事件投递完后调用
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == BackgroundTransfer.sessionID {
            BackgroundTransfer.backgroundCompletionHandler = completionHandler
        } else {
            completionHandler()
        }
    }
}

@main
struct LeapticApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var engine = SyncEngine()

    init() {
        LocalStore.migrateIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .environmentObject(engine.ble)
                .task {
                    engine.start()
                    // 恢复来电提醒开关（上次会话设置）
                    CallMonitor.shared.setEnabled(
                        UserDefaults.standard.bool(forKey: LocalStore.Key.notifyEnabled.rawValue))
                }
        }
    }
}
