import Foundation
import CallKit

// MARK: - 来电监听（CXCallObserver）
// iOS 不允许第三方 App 读取其他 App 的通知内容；来电状态系统有官方接口。
// 检测到来电响铃 → 推送 opcode 114 type=0（来电），戒指震动提示。
// 限制：仅在 App 进程存活时有效（前台 / 后台未被系统回收）。
final class CallMonitor: NSObject {
    static let shared = CallMonitor()

    private let observer = CXCallObserver()
    private var observing = false

    func setEnabled(_ on: Bool) {
        if on {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        guard !observing else { return }
        observing = true
        observer.setDelegate(self, queue: DispatchQueue.main)
    }

    private func stop() {
        guard observing else { return }
        observing = false
        observer.setDelegate(nil, queue: nil)
    }
}

extension CallMonitor: CXCallObserverDelegate {
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        // 响铃：非本机拨出、尚未接通、未结束 = 振铃中
        guard !call.isOutgoing, !call.hasConnected, !call.hasEnded else { return }
        Task { @MainActor in
            // 号码拿不到（iOS 隐私限制），推默认数字让戒指按来电处理
            try? await SyncEngine.active?.pushMessage(type: .call, text: "10000")
        }
    }
}
