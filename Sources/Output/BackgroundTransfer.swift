import Foundation

// MARK: - 后台上传（background URLSession）
// Intervals.icu 的 PUT 走后台会话：App 被系统挂起甚至回收后，请求仍由系统发完；
// App 被后台事件拉起时由 AppDelegate 收下完成回调（handleEventsForBackgroundURLSession）。
// background 会话只接受文件上传，body 先落临时文件。
final class BackgroundTransfer: NSObject, URLSessionTaskDelegate {
    static let sessionID = "icu.leaptic.intervals.upload"
    static let shared = BackgroundTransfer()

    /// 系统把 App 拉起投递后台会话事件时暂存的完成回调
    static var backgroundCompletionHandler: (() -> Void)?

    private let lock = NSLock()
    private var continuations: [Int: CheckedContinuation<Int, Error>] = [:]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// 后台会话上传，返回 HTTP 状态码
    func upload(_ request: URLRequest, body: Data) async throws -> Int {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bg-upload-\(UUID().uuidString).json")
        try body.write(to: fileURL)

        var req = request
        req.httpBody = nil // 后台会话从文件读 body
        let task = session.uploadTask(with: req, fromFile: fileURL)
        task.taskDescription = fileURL.absoluteString // 完成后清理临时文件

        return try await withCheckedThrowingContinuation { cont in
            lock.lock()
            continuations[task.taskIdentifier] = cont
            lock.unlock()
            task.resume()
        }
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let desc = task.taskDescription, let u = URL(string: desc) {
            try? FileManager.default.removeItem(at: u)
        }
        lock.lock()
        let cont = continuations.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let cont else { return }
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume(returning: (task.response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            let done = Self.backgroundCompletionHandler
            Self.backgroundCompletionHandler = nil
            done?()
        }
    }
}
