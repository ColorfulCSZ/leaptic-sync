import SwiftUI

// MARK: - 推送到戒指（测试 + 手动推送）
// opcode 114 NO_ACK；文本 UTF-8 自动 11 字节分包（≤66 字节）
struct MessagePushView: View {
    @EnvironmentObject var engine: SyncEngine

    @State private var type: FrameCodec.PushMsgType = .sms
    @State private var text = "测试消息"
    @State private var sending = false
    @State private var result: String?
    @State private var resultOK = false

    var body: some View {
        Form {
            Section("消息类型") {
                Picker("类型", selection: $type) {
                    ForEach(FrameCodec.PushMsgType.allCases) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                .pickerStyle(.menu)
            }

            Section("内容") {
                TextField("推送到戒指的文本（≤66 字节）", text: $text, axis: .vertical)
                    .lineLimit(2...4)
                Text("UTF-8 \(Array(text.utf8).count) / 66 字节，戒指端每屏显示 11 字节一包；超长时无法发送")
                    .font(.caption2)
                    .foregroundColor(Array(text.utf8).count > 66 ? .orange : .secondary)
            }

            Section {
                Button {
                    Task { await send() }
                } label: {
                    if sending {
                        HStack { ProgressView(); Text("发送中…") }
                    } else {
                        Label("推送到戒指", systemImage: "paperplane.fill")
                    }
                }
                .disabled(sending || engine.bleState != .ready || Array(text.utf8).count > 66)

                if let result {
                    Text(result)
                        .font(.footnote)
                        .foregroundColor(resultOK ? .green : .red)
                }
            } footer: {
                Text("来电类型建议只发数字（官方 App 行为）。iOS 系统限制：本 App 无法读取微信/短信等其他 App 的通知，可在快捷指令里建自动化调用本页的\"推送到戒指\"指令。")
                    .font(.footnote)
            }
        }
        .navigationTitle("推送到戒指")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func send() async {
        sending = true
        defer { sending = false }
        do {
            try await engine.pushMessage(type: type, text: text)
            resultOK = true
            result = "已发送（\(FrameCodec.pushMessagePackets(type: type, text: text).count) 包）——看戒指有没有震动/亮屏"
        } catch {
            resultOK = false
            result = error.localizedDescription
        }
    }
}
