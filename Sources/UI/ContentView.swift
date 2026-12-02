import SwiftUI

// MARK: - 主界面：两栏（健康 / 设备）
// 设备页包含设备管理与全部设置，结构精简；找手机事件全屏弹窗 + 响铃
struct ContentView: View {
    @StateObject private var monitor = DevicePushMonitor.shared

    var body: some View {
        TabView {
            HealthView()
                .tabItem { Label("健康", systemImage: "waveform.path.ecg") }
            DeviceView()
                .tabItem { Label("设备", systemImage: "applewatch") }
        }
        .environmentObject(monitor)
        .alert("戒指在找手机", isPresented: $monitor.findPhoneAlertActive) {
            Button("停止响铃", role: .cancel) {
                monitor.stopFindPhoneAlert()
            }
        } message: {
            Text("按戒指侧的按键停止，或点下方按钮。")
        }
    }
}
