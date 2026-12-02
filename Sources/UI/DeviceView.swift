import Foundation
import SwiftUI

// MARK: - 设备页：状态 / 同步 / 找设备 / 扫描连接
struct DeviceView: View {
    @EnvironmentObject var engine: SyncEngine
    @EnvironmentObject var ble: BLESession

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

                Section("同步") {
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

                    if let msg = engine.actionMessage {
                        Text(msg).font(.footnote).foregroundColor(.secondary)
                    }

                    Text("打开 App 或戒指连上时会自动同步，健康页也有同步按钮；设置页可选分钟级自动刷新。协议支持按天补拉，数据不会丢。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("闹钟") {
                    NavigationLink {
                        AlarmView()
                    } label: {
                        Label("闹钟管理", systemImage: "alarm")
                    }
                }

                Section("找设备") {
                    Button {
                        Task { await engine.findDevice() }
                    } label: {
                        Label("让戒指震动", systemImage: "waveform.and.magnifyingglass")
                    }
                    .disabled(engine.bleState != .ready)
                }

                Section("扫描设备") {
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

                    if ble.discovered.isEmpty {
                        Text("把戒指从充电盒取出、靠近手机后再扫描。名称含 Leaptic / Oudmon / Ring 的设备会自动连接，也可手动点选。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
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
            }
            .navigationTitle("设备")
        }
    }
}
