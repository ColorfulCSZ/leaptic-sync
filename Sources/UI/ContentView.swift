import SwiftUI

// MARK: - 主界面：两栏（健康 / 设备）
// 设备页包含设备管理与全部设置，结构精简
struct ContentView: View {
    var body: some View {
        TabView {
            HealthView()
                .tabItem { Label("健康", systemImage: "waveform.path.ecg") }
            DeviceView()
                .tabItem { Label("设备", systemImage: "applewatch") }
        }
    }
}
