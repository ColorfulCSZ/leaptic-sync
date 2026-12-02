import AppIntents
import Foundation

// MARK: - 快捷指令入口（iOS 16 AppIntents）
// 用法：快捷指令 App → 自动化 → 例：收到短信（指定发件人）→ 运行"推送到戒指"。
// 也可在快捷指令里手动编排：文本 + 类型 → 推送到戒指。
struct PushToRingIntent: AppIntent {
    static var title: LocalizedStringResource = "推送到戒指"
    static var description = IntentDescription(
        "把文本推送到 Leaptic 戒指显示并震动。可配合快捷指令自动化（收到短信、专注模式、定时等）。"
    )

    @Parameter(title: "类型", default: "短信")
    var typeName: String

    @Parameter(title: "文本", default: "测试消息")
    var text: String

    func perform() async throws -> some IntentResult {
        guard let engine = await MainActor.run(body: { SyncEngine.active }) else {
            throw NSError(
                domain: "PushToRing", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "请先打开 Leaptic App 一次再使用此指令"]
            )
        }
        let type = FrameCodec.PushMsgType.allCases.first { $0.displayName == typeName } ?? .sms
        try await engine.pushMessage(type: type, text: text)
        return .result()
    }
}
