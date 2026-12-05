import Foundation
import SwiftUI

// MARK: - 闹钟管理
// 列表 + 启用开关 + 增删改；读写走 opcode 36/35（jadx AlarmEntity 布局）。
// 槽位 0..<8，设备实际槽数以读取结果为准；删除 = 写入"关闭+清空"槽位。
struct AlarmView: View {
    @EnvironmentObject var engine: SyncEngine

    @State private var alarms: [RingAlarm] = []
    @State private var loading = false
    @State private var message: String?
    @State private var editing: RingAlarm?
    @State private var unsupported = false

    var body: some View {
        List {
            if let message {
                Section {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(unsupported ? .orange : .secondary)
                }
            }

            if !alarms.isEmpty {
                Section("已设闹钟") {
                    ForEach(alarms) { alarm in
                        alarmRow(alarm)
                    }
                    .onDelete(perform: delete)
                }
            }

            Section {
                Button {
                    Task { await load() }
                } label: {
                    if loading {
                        HStack { ProgressView(); Text("读取中…") }
                    } else {
                        Label("重新读取戒指闹钟", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(loading)

                Button {
                    guard let idx = freeIndex() else { return }
                    editing = RingAlarm(index: idx, enabled: true,
                                        hour: 7, minute: 0, weekMask: 0)
                } label: {
                    Label("添加闹钟", systemImage: "plus")
                }
                .disabled(unsupported)
            } footer: {
                Text(unsupported
                     ? "2026-12-04 真机探测确认：本戒指固件不支持闹钟命令（读/写均回 0xEE，大数据通道无数据）。页面保留，等固件更新后可直接使用。"
                     : "闹钟存在戒指里，手机不在身边也会按设定时间震动。最多 8 个槽位。")
                    .font(.footnote)
            }
        }
        .navigationTitle("闹钟")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .sheet(item: $editing) { alarm in
            AlarmEditorView(alarm: alarm) { updated in
                Task { await save(updated) }
            }
        }
    }

    // MARK: 行

    @ViewBuilder
    private func alarmRow(_ alarm: RingAlarm) -> some View {
        Button {
            editing = alarm
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(alarm.timeText)
                        .font(.title2.monospacedDigit())
                        .foregroundColor(alarm.enabled ? .primary : .secondary)
                    Text(alarm.repeatText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { alarm.enabled },
                    set: { newValue in
                        Task { await save(RingAlarm(
                            index: alarm.index, enabled: newValue,
                            hour: alarm.hour, minute: alarm.minute, weekMask: alarm.weekMask)) }
                    }
                ))
                .labelsHidden()
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: 动作

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let list = try await engine.readAlarms()
            // 过滤全零空槽（设备对未使用槽位回全零记录）
            alarms = list.filter { $0.enabled || $0.hour != 0 || $0.minute != 0 || $0.weekMask != 0 }
                .sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
            unsupported = false
            message = alarms.isEmpty ? "戒指里还没有闹钟，点下方\"添加闹钟\"。" : nil
        } catch {
            unsupported = (error as? SyncEngine.AlarmError) == .unsupported
            message = error.localizedDescription
        }
    }

    private func save(_ alarm: RingAlarm) async {
        do {
            try await engine.saveAlarm(alarm)
            message = "已保存闹钟 \(alarm.timeText)"
            await load()
        } catch {
            message = error.localizedDescription
        }
    }

    private func delete(at offsets: IndexSet) {
        let victims = offsets.map { alarms[$0] }
        Task {
            for v in victims {
                // 删除 = 写成"关闭 + 清空"槽位
                try? await engine.saveAlarm(RingAlarm(
                    index: v.index, enabled: false, hour: 0, minute: 0, weekMask: 0))
            }
            await load()
        }
    }

    /// 下一个空闲槽位；8 槽全满返回 nil（调用方禁止添加，避免静默覆盖槽 0）
    private func freeIndex() -> Int? {
        for i in 0..<8 where !alarms.contains(where: { $0.index == i }) {
            return i
        }
        return nil
    }
}

// MARK: - 闹钟编辑器

struct AlarmEditorView: View {
    @Environment(\.dismiss) private var dismiss

    @State var alarm: RingAlarm
    let onSave: (RingAlarm) -> Void

    private let dayNames = ["一", "二", "三", "四", "五", "六", "日"]

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("时间", selection: timeBinding, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.wheel)
                    .frame(maxHeight: 160)

                Section("重复") {
                    HStack(spacing: 8) {
                        ForEach(0..<7, id: \.self) { i in
                            dayChip(i)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    HStack(spacing: 12) {
                        quickButton("仅一次", mask: 0)
                        quickButton("工作日", mask: 0b0011111)
                        quickButton("每天", mask: 0x7F)
                    }
                    .buttonStyle(.borderless)
                }

                Toggle("启用", isOn: $alarm.enabled)
            }
            .navigationTitle("闹钟")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(alarm)
                        dismiss()
                    }
                }
            }
        }
    }

    private func dayChip(_ i: Int) -> some View {
        let on = (alarm.weekMask >> UInt8(i)) & 1 == 1
        return Button {
            alarm.weekMask ^= UInt8(1 << i)
        } label: {
            Text(dayNames[i])
                .font(.subheadline)
                .frame(width: 34, height: 34)
                .background(Circle().fill(on ? Color.accentColor : Color(uiColor: .secondarySystemBackground)))
                .foregroundColor(on ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private func quickButton(_ title: String, mask: UInt8) -> some View {
        Button(title) { alarm.weekMask = mask }
    }

    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: alarm.hour, minute: alarm.minute, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                alarm.hour = c.hour ?? 0
                alarm.minute = c.minute ?? 0
            }
        )
    }
}
