import SwiftUI

// MARK: - 主界面：三栏（健康 / 设备 / 设置）
// 布局参考 PulseLoop、RingConn / 小米运动健康的「健康-设备-我的」结构
struct ContentView: View {
    var body: some View {
        TabView {
            HealthView()
                .tabItem { Label("健康", systemImage: "waveform.path.ecg") }
            DeviceView()
                .tabItem { Label("设备", systemImage: "antenna.radiowaves.left.and.right") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
    }
}

// MARK: - 设置页：戒指监测开关 / Intervals.icu / 同步
struct SettingsView: View {
    @EnvironmentObject var engine: SyncEngine

    @AppStorage(LocalStore.Key.hrMonitorEnabled.rawValue) private var hrMonitorEnabled = true
    @AppStorage(LocalStore.Key.hrIntervalMinutes.rawValue) private var hrIntervalMinutes = 5
    @AppStorage(LocalStore.Key.hrvEnabled.rawValue) private var hrvEnabled = true
    @AppStorage(LocalStore.Key.spo2Enabled.rawValue) private var spo2Enabled = true
    @AppStorage(LocalStore.Key.pressureEnabled.rawValue) private var pressureEnabled = true
    @AppStorage(LocalStore.Key.temperatureEnabled.rawValue) private var temperatureEnabled = true
    @AppStorage(LocalStore.Key.notifyEnabled.rawValue) private var notifyEnabled = false
    @AppStorage(LocalStore.Key.alarmEnabled.rawValue) private var alarmEnabled = false

    @AppStorage(LocalStore.Key.apiKey.rawValue) private var apiKey = ""
    @AppStorage(LocalStore.Key.athleteId.rawValue) private var athleteId = "0"
    @AppStorage(LocalStore.Key.backfillDays.rawValue) private var backfillDays = 7
    @AppStorage(LocalStore.Key.autoSyncMinutes.rawValue) private var autoSyncMinutes = 10

    @State private var testing = false
    @State private var testResult: String?

    var body: some View {
        NavigationStack {
            List {
                Section("戒指监测") {
                Toggle("心率监测", isOn: $hrMonitorEnabled)
                if hrMonitorEnabled {
                    Picker("心率采集间隔", selection: $hrIntervalMinutes) {
                        ForEach([1, 5, 10, 30, 60], id: \.self) { m in
                            Text("\(m) 分钟").tag(m)
                        }
                    }
                }
                Toggle("HRV 监测", isOn: $hrvEnabled)
                Toggle("血氧监测", isOn: $spo2Enabled)
                Toggle("压力监测", isOn: $pressureEnabled)
                Toggle("体温监测", isOn: $temperatureEnabled)

                Button {
                    Task { await engine.applyDeviceSettings() }
                } label: {
                    Text("应用到戒指")
                }
                .disabled(engine.bleState != .ready)

                if let msg = engine.actionMessage {
                    Text(msg).font(.footnote).foregroundColor(.secondary)
                }

                Text("间隔越短精度越高、越耗电（默认 5 分钟）。点\"应用到戒指\"立即生效；每次同步也会自动应用这些设置。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            Section("消息与提醒") {
                Toggle("消息通知", isOn: $notifyEnabled)
                    .disabled(true)
                Toggle("闹钟", isOn: $alarmEnabled)
                    .disabled(true)
                Text("协议已确认（消息推送 opcode 81 / 读闹钟 opcode 36），下一批接入后开关自动生效。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            Section("Intervals.icu") {
                SecureField("API key（Settings → Developer Settings 生成）", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Athlete ID（默认 0 = 当前用户）", text: $athleteId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    Task { await test() }
                } label: {
                    if testing {
                        HStack { ProgressView(); Text("测试中…") }
                    } else {
                        Text("测试连接")
                    }
                }
                .disabled(apiKey.isEmpty || testing)

                if let r = testResult {
                    Text(r).font(.footnote).foregroundColor(.secondary)
                }
            }

            Section("同步") {
                Stepper("补拉最近 \(backfillDays) 天", value: $backfillDays, in: 1...30)

                Picker("自动刷新间隔", selection: $autoSyncMinutes) {
                    Text("关闭").tag(0)
                    ForEach([1, 5, 10, 30, 60], id: \.self) { m in
                        Text("每 \(m) 分钟").tag(m)
                    }
                }
                Text("打开 App、戒指连上时会自动同步（后台蓝牙唤醒时会快拉当日心率 / HRV / 压力）；此间隔控制前台自动快拉的频率。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            Section {
                Text("API key 仅保存在本机 UserDefaults，随请求以 Basic 认证发往 intervals.icu。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            }
            .navigationTitle("设置")
            .onChange(of: autoSyncMinutes) { _ in
                engine.scheduleAutoRefresh()
            }
        }
    }

    private func test() async {
        testing = true
        testResult = nil
        defer { testing = false }
        let client = IntervalsClient(apiKey: apiKey, athleteId: athleteId.isEmpty ? "0" : athleteId)
        do {
            try await client.testConnection()
            testResult = "连接成功"
        } catch {
            testResult = "失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
        }
    }
}
