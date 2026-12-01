import Foundation

// MARK: - 同步编排（规格 §6）
// 时序：校时(1) → 数据分布(70) → 按 dayOffset 补拉 心率(21)/HRV(57)/睡眠(68) → 电量(3)
// 然后写 Apple 健康 + 上传 Intervals.icu。命令严格串行（逐条 await）。
@MainActor
final class SyncEngine: ObservableObject {
    enum Phase: Equatable {
        case idle
        case syncing(String)
        case done
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var isSyncing = false
    @Published var lastSync: Date?
    @Published var battery: Int?
    @Published var bleState: BLESession.LinkState = .idle
    @Published var firmware: String?

    let ble = BLESession()
    private lazy var commands = CommandClient(ble: ble)
    private let health = HealthKitWriter()
    private var store = LocalStore()
    private var started = false

    /// 启动：接线回调、请求健康授权、启动 BLE
    func start() {
        guard !started else { return }
        started = true
        ble.onStateChange = { [weak self] s in
            Task { @MainActor in self?.bleState = s }
        }
        ble.start()
        lastSync = store.lastSyncDate
        Task {
            // 健康授权失败不阻塞同步（写入时会再次报错）
            try? await health.requestAuthorization()
        }
    }

    /// 手动/自动触发一次完整同步
    func syncNow() async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        do {
            // 1. 连接（未连接则等待扫描+连接完成）
            if !ble.isReady {
                phase = .syncing("正在连接戒指…")
                ble.start()
                try await waitUntilReady(timeout: 30)
            }

            // 2. 校时（设备时间是所有数据的基准；可能无应答，不视为失败）
            phase = .syncing("校时…")
            _ = try? await commands.execute(
                .setTime,
                payload: FrameCodec.setTimePayload(),
                timeout: 3,
                optionalResponse: true,
                makeParser: { AckParser() }
            )

            // 3. 数据分布：判断哪些 dayOffset 有数据
            phase = .syncing("查询数据分布…")
            let distribution = try await commands.execute(
                .dataDistribution,
                timeout: 5
            ) { DistributionParser() }

            let days = store.backfillDays
            var summaries: [DaySummary] = []

            // 4. 按天补拉
            for d in 0..<max(1, days) {
                phase = .syncing("同步第 \(d + 1)/\(days) 天…")
                var hr: DayHeartRateData?
                var hrv: DayHRVData?

                // 位图判断（bit0=dayOffset0，顺序待真机验证；今天始终尝试）
                if d == 0 || distribution.hasData(dayOffset: d) {
                    let hrParsed = try? await commands.execute(
                        .heartRateHistory,
                        payload: FrameCodec.heartRatePayload(dayOffset: d),
                        timeout: 30
                    ) { HeartRateParser(dayOffset: d) }
                    if let p = hrParsed {
                        hr = DayHeartRateData(dayOffset: d, intervalMinutes: p.result.intervalMinutes, slots: p.result.slots)
                    }

                    let hrvParsed = try? await commands.execute(
                        .hrv,
                        payload: FrameCodec.hrvPayload(dayOffset: d),
                        timeout: 30
                    ) { HRVParser() }
                    if let p = hrvParsed {
                        hrv = DayHRVData(dayOffset: d, slots: p.result.slots)
                    }
                }

                // 睡眠：唤醒日 = d；需要 d 当天段 + d+1 前一晚段（跨午夜，见 SleepAnalyzerUtils）
                let segToday = (try? await commands.execute(
                    .sleepDetails,
                    payload: FrameCodec.sleepPayload(dayOffset: d),
                    timeout: 30
                ) { SleepParser() })?.segments ?? []
                let segPrev = (try? await commands.execute(
                    .sleepDetails,
                    payload: FrameCodec.sleepPayload(dayOffset: d + 1),
                    timeout: 30
                ) { SleepParser() })?.segments ?? []

                let blocks = Self.buildSleepBlocks(dayOffset: d, prevEveningSegments: segPrev, todaySegments: segToday)
                summaries.append(DaySummary(
                    dayOffset: d,
                    dayStart: DeviceTime.localMidnight(dayOffset: d),
                    heartRate: hr,
                    hrv: hrv,
                    sleepBlocks: blocks,
                    battery: nil
                ))
            }

            // 5. 电量
            phase = .syncing("读取电量…")
            if let bat = try? await commands.execute(.battery, timeout: 5) { BatteryParser() } {
                battery = bat.level
            }

            // 6. 输出：Apple 健康 + Intervals.icu
            phase = .syncing("写入 Apple 健康…")
            for s in summaries {
                try? await health.write(summary: s)
            }

            let key = store.apiKey
            if !key.isEmpty {
                phase = .syncing("上传 Intervals.icu…")
                let client = IntervalsClient(apiKey: key, athleteId: store.athleteId)
                for s in summaries {
                    try? await client.upload(summary: s)
                }
            }

            store.lastSyncDate = Date()
            lastSync = Date()
            firmware = ble.firmware
            phase = .done
        } catch {
            phase = .failed(Self.describe(error))
        }
    }

    // MARK: - 睡眠段合并（参考 SleepAnalyzerUtils.e 的窗口与分期规则）

    /// 唤醒日 dayOffset 的睡眠块：
    /// 窗口 = 前一日（dayOffset+1）段号 >= 71（17:45 之后）+ 当日（dayOffset）段号 <= 71
    static func buildSleepBlocks(dayOffset: Int,
                                 prevEveningSegments: [SleepSegmentData],
                                 todaySegments: [SleepSegmentData]) -> [SleepBlock] {
        var blocks: [SleepBlock] = []
        let prevStart = DeviceTime.localMidnight(dayOffset: dayOffset + 1)
        let dayStart = DeviceTime.localMidnight(dayOffset: dayOffset)

        for seg in prevEveningSegments where seg.timeIndex >= 71 {
            let base = prevStart.addingTimeInterval(TimeInterval(seg.timeIndex) * 900)
            blocks.append(contentsOf: makeBlocks(for: seg, base: base))
        }
        for seg in todaySegments where seg.timeIndex <= 71 {
            let base = dayStart.addingTimeInterval(TimeInterval(seg.timeIndex) * 900)
            blocks.append(contentsOf: makeBlocks(for: seg, base: base))
        }

        blocks.sort { $0.start < $1.start }
        return merge(blocks)
    }

    /// 单段 → 睡眠块（分期语义待 Phase 3 真机校验，见规格 §7）
    private static func makeBlocks(for seg: SleepSegmentData, base: Date) -> [SleepBlock] {
        guard seg.kind >= 1, seg.kind <= 6, seg.durationMin > 0 else { return [] }
        let dur = TimeInterval(min(seg.durationMin, 15)) * 60
        var start = base
        var end = base.addingTimeInterval(dur)
        if seg.kind == 1 {
            // 入睡起点段：睡眠落在段尾部（SleepAnalyzerUtils: start = 段起点 + (15-dur) 分钟）
            start = base.addingTimeInterval(TimeInterval(15 - min(seg.durationMin, 15)) * 60)
            end = base.addingTimeInterval(15 * 60)
        }
        let stage: SleepStage
        if seg.kind == 6 {
            stage = .unspecified
        } else if seg.quality == 128 {
            stage = .awake            // 清醒
        } else if seg.quality <= 50 {
            stage = .deep             // 深睡
        } else {
            stage = .light            // 浅睡
        }
        return [SleepBlock(start: start, end: end, stage: stage)]
    }

    /// 合并相邻同分期块（间隔 < 1 分钟视为连续）
    private static func merge(_ blocks: [SleepBlock]) -> [SleepBlock] {
        var out: [SleepBlock] = []
        for b in blocks {
            if var last = out.last, last.stage == b.stage,
               b.start.timeIntervalSince(last.end) < 60 {
                last.end = b.end
                out[out.count - 1] = last
            } else {
                out.append(b)
            }
        }
        return out
    }

    // MARK: - 辅助

    private func waitUntilReady(timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !ble.isReady {
            if Date() > deadline {
                throw CommandClient.CommandError.notConnected
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
