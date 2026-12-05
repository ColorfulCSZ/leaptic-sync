import Foundation

// MARK: - Intervals.icu 上传
// REST API：HTTP Basic 认证（用户名固定 "API_KEY"，密码为 Settings → Developer Settings 生成的 API key）。
// 每日 wellness：GET/PUT /api/v1/athlete/{id}/wellness/{yyyy-MM-dd}，athlete id 用 "0" 表示当前用户。
// 策略：先 GET 当日文档合并字段再 PUT，避免覆盖其他来源（如手表）写入的字段。
struct IntervalsClient {
    struct IntervalsError: Error, LocalizedError {
        var errorDescription: String?
    }

    var apiKey: String
    var athleteId: String = "0"

    private static let base = "https://intervals.icu/api/v1/athlete"
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone.current
        return f
    }()

    /// 上传单日 wellness。
    /// nightHRV：夜间巡测当日有效会话的中位数（毫秒），比固件小时级历史的均值更准，非空时优先。
    func upload(summary: DaySummary, nightHRV: Double? = nil) async throws {
        guard !apiKey.isEmpty else {
            throw IntervalsError(errorDescription: "未配置 Intervals.icu API key")
        }
        let dateStr = summary.wellnessDate
        guard let url = URL(string: "\(Self.base)/\(athleteId)/wellness/\(dateStr)") else {
            throw IntervalsError(errorDescription: "URL 无效")
        }

        // 1) GET 当日文档。404 = 当日无数据（从空文档开始）；
        // 网络错误 / 其他状态码则中止上传——空文档合并会把手表等其他来源写入的字段清掉
        var doc: [String: Any] = [:]
        var getReq = URLRequest(url: url)
        applyCommon(&getReq)
        getReq.httpMethod = "GET"
        let getData: Data
        let getResp: URLResponse
        do {
            (getData, getResp) = try await URLSession.shared.data(for: getReq)
        } catch {
            throw IntervalsError(errorDescription: "无法读取 Intervals 当日文档（\(error.localizedDescription)），已中止上传以保护其他来源数据")
        }
        if let http = getResp as? HTTPURLResponse, http.statusCode != 200 && http.statusCode != 404 {
            throw IntervalsError(errorDescription: "Intervals 返回 HTTP \(http.statusCode)，已中止上传")
        }
        if getResp is HTTPURLResponse,
           let obj = try? JSONSerialization.jsonObject(with: getData) as? [String: Any] {
            doc = obj
        }

        // 2) 合并本次同步的字段
        doc["id"] = dateStr
        if let v = summary.restingHR {
            doc["restingHR"] = v
        }
        if let v = summary.avgSleepingHR {
            doc["avgSleepingHR"] = Int(v.rounded())
        }
        if let v = nightHRV ?? summary.avgHRV {
            let ms = Int(v.rounded())
            doc["hrv"] = ms
            doc["hrvSDNN"] = ms
        }
        if !summary.sleepBlocks.isEmpty {
            doc["sleepSecs"] = summary.sleepingSeconds
            // 睡眠分期秒数（Intervals wellness 支持，用于恢复度计算）
            let stages = summary.sleepStageMinutes
            doc["deepSecs"] = stages.deep * 60
            doc["lightSecs"] = stages.light * 60
            doc["remSecs"] = stages.rem * 60
            doc["awakeSecs"] = stages.awake * 60
        }
        if let steps = summary.steps, steps > 0 {
            doc["steps"] = steps
        }
        // sleepScore 暂不估算（待 Phase 3 用官方数据校准后再补）

        // 3) PUT 回写（后台会话：App 被挂起/回收后系统仍会把请求发完）
        var putReq = URLRequest(url: url)
        applyCommon(&putReq)
        putReq.httpMethod = "PUT"
        let body = try JSONSerialization.data(withJSONObject: doc)
        let status = try await BackgroundTransfer.shared.upload(putReq, body: body)
        guard (200..<300).contains(status) else {
            throw IntervalsError(errorDescription: "Intervals.icu 返回 HTTP \(status)")
        }
    }

    /// 测试 API key 是否有效（GET 当日 wellness；404 = 当日无数据但认证通过）
    func testConnection() async throws {
        guard !apiKey.isEmpty else {
            throw IntervalsError(errorDescription: "未配置 Intervals.icu API key")
        }
        let dateStr = Self.dateFormatter.string(from: Date())
        guard let url = URL(string: "\(Self.base)/\(athleteId)/wellness/\(dateStr)") else {
            throw IntervalsError(errorDescription: "URL 无效")
        }
        var req = URLRequest(url: url)
        applyCommon(&req)
        let (_, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 || code == 404 else {
            throw IntervalsError(errorDescription: "连接失败：HTTP \(code)")
        }
    }

    private func applyCommon(_ req: inout URLRequest) {
        // Basic 认证：用户名固定 "API_KEY"，密码为 API key（见官方 API 文档）
        let cred = Data("API_KEY:\(apiKey)".utf8).base64EncodedString()
        req.setValue("Basic \(cred)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Cloudflare 对非浏览器 UA 有挑战风险，使用接近浏览器的 UA
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) LeapticSync/1.0",
                     forHTTPHeaderField: "User-Agent")
    }
}
