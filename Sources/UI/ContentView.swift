import SwiftUI

// MARK: - 主界面：连接状态 / 最近同步 / 立即同步
struct ContentView: View {
    @EnvironmentObject var engine: SyncEngine

    var body: some View {
        NavigationStack {
            List {
                Section("戒指") {
                    LabeledContent("连接状态", value: engine.bleState.description)
                    if let fw = engine.firmware {
                        LabeledContent("固件版本", value: fw)
                    }
                    if let b = engine.battery {
                        LabeledContent("电量", value: "\(b)%")
                    }
                }

                Section("同步") {
                    LabeledContent("最近同步") {
                        if let t = engine.lastSync {
                            Text(t.formatted(date: .abbreviated, time: .shortened))
                        } else {
                            Text("从未同步").foregroundColor(.secondary)
                        }
                    }

                    Button {
                        Task { await engine.syncNow() }
                    } label: {
                        if engine.isSyncing {
                            HStack {
                                ProgressView()
                                Text("同步中…")
                            }
                        } else {
                            Text("立即同步")
                        }
                    }
                    .disabled(engine.isSyncing)

                    switch engine.phase {
                    case .syncing(let msg):
                        Text(msg).font(.footnote).foregroundColor(.secondary)
                    case .failed(let msg):
                        Text(msg).font(.footnote).foregroundColor(.red)
                    case .done:
                        Text("同步完成").font(.footnote).foregroundColor(.green)
                    case .idle:
                        EmptyView()
                    }
                }

                Section {
                    Text("提示：iOS 后台蓝牙唤醒由系统调度，自动同步频率不保证。建议每天打开 App 点一次\"立即同步\"；协议支持按天补拉，数据不会丢。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Leaptic 同步")
            .toolbar {
                NavigationLink {
                    SettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
            }
        }
    }
}

// MARK: - 设置页：Intervals.icu API key / 补拉天数
struct SettingsView: View {
    @AppStorage(LocalStore.Key.apiKey.rawValue) private var apiKey = ""
    @AppStorage(LocalStore.Key.athleteId.rawValue) private var athleteId = "0"
    @AppStorage(LocalStore.Key.backfillDays.rawValue) private var backfillDays = 7

    @State private var testing = false
    @State private var testResult: String?

    var body: some View {
        List {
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
            }

            Section {
                Text("API key 仅保存在本机 UserDefaults，随请求以 Basic 认证发往 intervals.icu。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("设置")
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
