import SwiftUI

// MARK: - 按键调试日志（设备推送帧记录 + 触发映射调节）
// 真机验证流程：进本页 → 按戒指按键 → 日志出现推送帧 →
// 把对应帧的 opcode 填进下方"拍照触发/找手机触发"，再按一次验证动作。
struct PushLogView: View {
    @EnvironmentObject var monitor: DevicePushMonitor

    @State private var cameraOpcode = DevicePushMonitor.cameraOpcode
    @State private var findPhoneOpcode = DevicePushMonitor.findPhoneOpcode

    var body: some View {
        List {
            Section("触发映射") {
                Stepper(value: $cameraOpcode, in: 1...127) {
                    HStack {
                        Text("拍照触发 opcode")
                        Spacer()
                        Text("\(cameraOpcode) (0x\(String(cameraOpcode, radix: 16)))")
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(.blue)
                    }
                }
                .onChange(of: cameraOpcode) { DevicePushMonitor.cameraOpcode = $0 }

                Stepper(value: $findPhoneOpcode, in: 1...127) {
                    HStack {
                        Text("找手机触发 opcode")
                        Spacer()
                        Text("\(findPhoneOpcode) (0x\(String(findPhoneOpcode, radix: 16)))")
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                }
                .onChange(of: findPhoneOpcode) { DevicePushMonitor.findPhoneOpcode = $0 }

                Text("已按官方源码确认：拍照推送 = opcode 2（载荷第 1 字节 2=拍照，1=进入相机 3=结束），找手机 = opcode 34，触控手势原始帧 = opcode 115 (0x73)。特殊固件可在上方微调。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Section("推送帧（新 → 旧，最多 60 条）") {
                if monitor.events.isEmpty {
                    Text("还没有收到推送帧。连接戒指后按它的按键试试。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(monitor.events) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(e.date.formatted(date: .omitted, time: .standard))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                        Text("\(e.isResponse ? "应答" : "推送") 0x\(String(e.opcode, radix: 16))")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(e.isResponse ? .secondary : (e.opcode == cameraOpcode ? .blue : (e.opcode == findPhoneOpcode ? .orange : .primary)))
                        Spacer()
                        if e.isValid {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundColor(.green)
                        }
                    }
                    Text(e.payloadHex)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }

            Section {
                Text("帧格式：[opcode|0x80应答位][14B 载荷][校验和]。绿色 = 校验通过。应答帧是 App 自己命令的回包，可以忽略。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("按键调试日志")
        .navigationBarTitleDisplayMode(.inline)
    }
}
