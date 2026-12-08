import Foundation
import SwiftUI

// MARK: - 设备页：设备状态 / 闹钟 / 找设备 / 监测设置 / Intervals.icu / 同步
// 设置从独立设置页并入本页，全局只保留「健康 / 设备」两个 Tab
struct DeviceView: View {
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var ble: BLESession

    // 戒指监测设置
    @AppStorage(LocalStore.Key.hrMonitorEnabled.rawValue) private var hrMonitorEnabled = true
    @AppStorage(LocalStore.Key.hrIntervalMinutes.rawValue) private var hrIntervalMinutes = 1
    @AppStorage(LocalStore.Key.hrvEnabled.rawValue) private var hrvEnabled = true
    @AppStorage(LocalStore.Key.spo2Enabled.rawValue) private var spo2Enabled = true
    @AppStorage(LocalStore.Key.pressureEnabled.rawValue) private var pressureEnabled = true
    @AppStorage(LocalStore.Key.temperatureEnabled.rawValue) private var temperatureEnabled = true
    @AppStorage(LocalStore.Key.cameraRemoteEnabled.rawValue) private var cameraRemoteEnabled = true
    @AppStorage(LocalStore.Key.findPhoneEnabled.rawValue) private var findPhoneEnabled = true
    @AppStorage(LocalStore.Key.notifyEnabled.rawValue) private var notifyEnabled = false

    // Intervals.icu
    @AppStorage(LocalStore.Key.apiKey.rawValue) private var apiKey = ""
    @AppStorage(LocalStore.Key.athleteId.rawValue) private var athleteId = "0"
    @AppStorage(LocalStore.Key.intervalsAutoSyncEnabled.rawValue) private var intervalsAutoSyncEnabled = true
    @AppStorage(LocalStore.Key.backfillDays.rawValue) private var backfillDays = 7
    @AppStorage(LocalStore.Key.autoSyncMinutes.rawValue) private var autoSyncMinutes = 10

    // 夜间 HRV 巡测
    @AppStorage(LocalStore.Key.nightPatrolEnabled.rawValue) private var nightPatrolEnabled = false
    @AppStorage(LocalStore.Key.nightPatrolFollowSleep.rawValue) private var nightPatrolFollowSleep = true
    @AppStorage(LocalStore.Key.nightPatrolInterval.rawValue) private var nightPatrolInterval = 30
    @AppStorage(LocalStore.Key.nightPatrolPrecise.rawValue) private var nightPatrolPrecise = false
    @State private var nightStart = Date()
    @State private var nightEnd = Date()

    @State private var testing = false
    @State private var testResult: String?

    var body: some View {
        NavigationStack {
            List {
                Section("设备状态") {
                    LabeledContent("连接状态", value: engine.bleState.description)
                    if let b = engine.battery {
                        LabeledContent("电量", value: "\(b)%")
                    }
                    if let fw = engine.firmware {
                        LabeledContent("固件版本", value: fw)
                    }
                    if let hw = ble.hardware {
                        LabeledContent("硬件版本", value: hw)
                    }
                    LabeledContent("最近同步") {
                        if let t = engine.lastSync {
                            Text(t.formatted(date: .abbreviated, time: .shortened))
                        } else {
                            Text("从未同步").foregroundColor(.secondary)
                        }
                    }
                    if engine.bleState == .ready {
                        Button("断开连接", role: .destructive) {
                            ble.disconnect()
                        }
                    }
                }

                Section("戒指") {
                    NavigationLink {
                        AlarmView()
                    } label: {
                        Label("闹钟管理", systemImage: "alarm")
                    }

                    Button {
                        Task { await engine.findDevice() }
                    } label: {
                        Label("让戒指震动", systemImage: "waveform.and.magnifyingglass")
                    }
                    .disabled(engine.bleState != .ready)

                    Button {
                        ble.scan()
                    } label: {
                        if ble.state == .scanning {
                            HStack { ProgressView(); Text("扫描中…") }
                        } else {
                            Label("扫描附近的戒指", systemImage: "antenna.radiowaves.left.and.right")
                        }
                    }
                    .disabled(engine.isSyncing)

                    if !ble.discovered.isEmpty {
                        ForEach(ble.discovered) { dev in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.name)
                                    Text("信号 \(dev.rssi) dBm")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Button("连接") {
                                    ble.connect(to: dev.id)
                                }
                                .buttonStyle(.bordered)
                                .disabled(engine.bleState == .ready)
                            }
                        }
                    }
                }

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

                    Text("间隔越短精度越高、越耗电（默认 1 分钟，睡眠期细节最全）；每次同步也会自动应用到戒指。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("睡眠 HRV 巡测") {
                    NavigationLink {
                        HrvMeasureView()
                    } label: {
                        Label("HRV 测量", systemImage: "waveform.ecg")
                    }

                    Toggle("夜间自动测量", isOn: $nightPatrolEnabled)
                        .onChange(of: nightPatrolEnabled) { _ in engine.scheduleNightPatrol() }

                    if nightPatrolEnabled {
                        Toggle("跟随睡眠监测窗口（推荐）", isOn: $nightPatrolFollowSleep)
                            .onChange(of: nightPatrolFollowSleep) { _ in engine.scheduleNightPatrol() }
                        if !nightPatrolFollowSleep {
                            DatePicker("就寝", selection: $nightStart, displayedComponents: .hourAndMinute)
                                .onChange(of: nightStart) { _ in saveNightWindow() }
                            DatePicker("起床", selection: $nightEnd, displayedComponents: .hourAndMinute)
                                .onChange(of: nightEnd) { _ in saveNightWindow() }
                        }
                        Picker("测量间隔", selection: $nightPatrolInterval) {
                            ForEach([15, 30, 60], id: \.self) { m in
                                Text("每 \(m) 分钟").tag(m)
                            }
                        }
                        Toggle("高精度模式（延长等待）", isOn: $nightPatrolPrecise)
                        if nightPatrolPrecise {
                            Text("戒指实测约 54 秒算出最终值并停止推流。高精度模式把会话上限从 80 秒放宽到 150 秒，容忍罕见的迟到值；配合 30–60 分钟间隔使用。")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        Text("开启「跟随睡眠监测」后，用最近 7 天真实入睡/醒来时间推断巡测窗口，前后各放宽 20 分钟；同步完成后还会按真实睡眠块过滤统计，清醒时测到的点不会混入睡眠 HRV。关闭时可手动指定窗口。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                Section("手机控制") {
                    Toggle("相机遥控（智能触控）", isOn: $cameraRemoteEnabled)
                    Toggle("找手机提醒", isOn: $findPhoneEnabled)
                    NavigationLink {
                        CameraView()
                    } label: {
                        Label("相机遥控", systemImage: "camera.viewfinder")
                    }
                    .disabled(!cameraRemoteEnabled)
                    Text("相机遥控：进入相机页自动武装戒指手势，长按拍照、退出自动解除。找手机：手机模式下按戒指按键，手机响铃并弹窗。开关对齐原厂「智能触控」。")
                        .font(.footnote)
                        .foregroundColor(.secondary)

                    NavigationLink {
                        PushLogView()
                    } label: {
                        Label("按键调试日志", systemImage: "terminal")
                    }
                    Text("按戒指按键，日志会记录推送帧；确认 opcode 后我再固化触发映射。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("消息与提醒") {
                    Toggle("来电震动提醒", isOn: $notifyEnabled)
                        .onChange(of: notifyEnabled) { on in
                            CallMonitor.shared.setEnabled(on)
                        }
                    NavigationLink {
                        MessagePushView()
                    } label: {
                        Label("推送到戒指", systemImage: "paperplane.fill")
                    }
                    Text("来电提醒在 App 运行期间有效；微信/短信等通知 iOS 不允许第三方读取，可在快捷指令建自动化调用\"推送到戒指\"。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("Intervals.icu") {
                    Toggle("自动上传到 Intervals.icu", isOn: $intervalsAutoSyncEnabled)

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

                    Text("关闭开关后，同步仍会更新本地数据和 Apple 健康，只停止上传 Intervals.icu。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("同步") {
                    Stepper("补拉最近 \(backfillDays) 天", value: $backfillDays, in: 1...30)

                    Picker("自动刷新间隔", selection: $autoSyncMinutes) {
                        Text("关闭").tag(0)
                        ForEach([1, 5, 10, 30, 60], id: \.self) { m in
                            Text("每 \(m) 分钟").tag(m)
                        }
                    }

                    Text("打开 App、戒指连上时自动同步；后台蓝牙唤醒时快拉当日数据。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section {
                    Text("API key 仅保存在本机，随请求以 Basic 认证发往 intervals.icu。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设备")
            .onChange(of: autoSyncMinutes) { _ in
                engine.scheduleAutoRefresh()
            }
            .onAppear { loadNightWindow() }
        }
    }

    // MARK: 夜间巡测时间窗（分钟 ↔ Date 转换）

    private func loadNightWindow() {
        let s = LocalStore()
        nightStart = Self.date(fromMinutes: s.nightStartMinutes)
        nightEnd = Self.date(fromMinutes: s.nightEndMinutes)
    }

    private func saveNightWindow() {
        var s = LocalStore()
        s.nightStartMinutes = Self.minutes(from: nightStart)
        s.nightEndMinutes = Self.minutes(from: nightEnd)
    }

    private static func date(fromMinutes m: Int) -> Date {
        Calendar.current.date(
            bySettingHour: m / 60, minute: m % 60, second: 0, of: Calendar.current.startOfDay(for: Date())
        ) ?? Date()
    }

    private static func minutes(from d: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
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
