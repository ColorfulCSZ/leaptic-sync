import SwiftUI

@main
struct LeapticApp: App {
    @StateObject private var engine = SyncEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .environmentObject(engine.ble)
                .task {
                    engine.start()
                }
        }
    }
}
