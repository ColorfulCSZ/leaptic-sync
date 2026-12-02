import Foundation

// MARK: - 同步编排（规格 §6）
// 时序：校时(1) → 下发监测设置(22/56/44/54/58) → 数据分布(70) → 按 dayOffset 补拉
// 心率(21)/HRV(57)/睡眠(68)/步数明细(67)/压力(20) → 今日步数(72) → 电量(3)
// 然后本地落盘 + 写 Apple 健康 + 上传 Intervals.icu。命令严格串行（逐条 await）。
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
    /// 逐日记录（UI 健康面板 / 7 天趋势）
    @Published var records: [DaySummary] = []
    /// 设置下发 / 找设备等一次性操作的结果提示
    @Published var actionMessage: String?

    let ble = BLESession()
    private lazy var commands = CommandClient(ble: ble)
    private let health = HealthKitWriter()
    private var store = LocalStore()
    private let recordStore = RecordStore()
    private var started = false
    /// 命令通道占用（同步与设置下发互斥，防 onNotification 回调被覆盖）
    private var commandBusy = false
    /// 自选分钟级自动刷新定时器（0 = 关闭）
    private var autoRefreshTimer: Timer?

    /// 启动：接线回调、请求健康授权、启动 BLE；启动后自动同步一次（节流 10 分钟）
    func start() {
        guard !started else { return }
        started = true
        records = recordStore.load()
        ble.onStateChange = { [weak self] s in
            Task { @MainActor in
                guard let self else { return }
                self.bleState = s
                // 连接就绪后自动同步一次（同样节流，避免反复触发）
                if s == .ready { self.autoSync() }
            }
        }
        ble.start()
        lastSync = store.lastSyncDate
        scheduleAutoRefresh()
        Task {
            // 健康授权失败不阻塞同步（写入时会再次报错）
            try? await health.requestAuthorization()
        }
        autoSync()
    }

    // MARK: - 自动同步（打开 App 即有数据，无须手动点）

    /// 自动同步入口：距上次成功同步 < 10 分钟则跳过（手动同步不受此限制）
    private func autoSync() {
        guard !isSyncing, !commandBusy else { return }
        if let t = lastSync, Date().timeIntervalSince(t) < 600 {
            return
        }
        Task { await syncNow() }
    }

    /// 自选分钟级自动刷新：前台按设置间隔（关闭/1/5/10/30/60 分钟）快拉当日心率/HRV/步数/压力。
    /// 仅在戒指已连接时执行；设置页修改间隔后调用本方法重新生效。
    func scheduleAutoRefresh() {
        autoRefreshTimer?.invalidate()
        autoRefreshTimer = nil
        let minutes = LocalStore().autoSyncMinutes
        guard minutes > 0 else { return }
        autoRefreshTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(minutes * 60),
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isSyncing, !self.commandBusy else { return }
                if self.ble.isReady {
                    await self.syncNow(quick: true)
                } else {
                    // 断线了：触发重连（连上后 onStateChange→ready 会自动同步）
                    self.ble.recover()
                }
            }
        }
    }

    /// 手动/自动触发一次完整同步；quick = true 只快拉当日（自动刷新用，命令量小）
    func syncNow(quick: Bool = false) async {
        guard !isSyncing, !commandBusy else { return }
        isSyncing = true
        commandBusy = true
        defer {
            isSyncing = false
            commandBusy = false
        }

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

            // 3. 下发监测设置（失败不致命；每次同步自动应用设置页配置）
            await sendSettings(quiet: true)

            // 4. 数据分布：判断哪些 dayOffset 有数据。
            // 查询失败不中断同步——按"每天都有数据"处理（无数据的天会返回空/终止符），
            // 保证断流后重连仍能补到数据
            phase = .syncing("查询数据分布…")
            let distribution = (try? await commands.execute(
                .dataDistribution,
                timeout: 5
            ) { DistributionParser() }) ?? DistributionParser.allData()

            let days = quick ? 1 : store.backfillDays
            var summaries: [DaySummary] = []

            // 5. 按天补拉
            for d in 0..<max(1, days) {
                phase = .syncing("同步第 \(d + 1)/\(days) 天…")
                var hr: DayHeartRateData?
                var hrv: DayHRVData?
                var stepSlots: [Int]?
                var pressure: [TimedValue] = []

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

                    // 步数明细：96 个 15 分钟段
                    if let stepsParsed = try? await commands.execute(
                        .stepsDetail,
                        payload: FrameCodec.stepsDetailPayload(dayOffset: d),
                        timeout: 30
                    ) { StepsDetailParser() } {
                        stepSlots = Self.buildStepSlots(from: stepsParsed.segments)
                    }

                    // 压力历史：50 条/次，按最后时间戳翻页
                    pressure = await fetchPressure(dayOffset: d)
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

                var summary = DaySummary(
                    dayOffset: d,
                    dayStart: DeviceTime.localMidnight(dayOffset: d),
                    heartRate: hr,
                    hrv: hrv,
                    sleepBlocks: blocks,
                    battery: nil,
                    steps: stepSlots.map { $0.reduce(0, +) },
                    stepSlots: stepSlots,
                    spo2: [],
                    pressure: pressure,
                    temperature: []
                )

                // 今日总步数（opcode 72）：明细求和为 0 时兜底
                if d == 0 {
                    let today = (try? await commands.execute(
                        .stepsToday,
                        timeout: 5
                    ) { StepsTodayParser() })?.result
                    if let total = today?.totalSteps, total > 0, (summary.steps ?? 0) == 0 {
                        summary.steps = total
                    }
                }

                summaries.append(summary)
            }

            // 6. 电量
            phase = .syncing("读取电量…")
            if let bat = try? await commands.execute(.battery, timeout: 5) { BatteryParser() } {
                battery = bat.level
            }

            // 7. 本地落盘 + 发布
            records = recordStore.upsert(summaries)

            // 8. 输出：Apple 健康 + Intervals.icu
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

    // MARK: - 设置下发 / 找设备

    /// 手动把设置页的监测开关下发到戒指（同步流程内也会自动应用）
    func applyDeviceSettings() async {
        guard !commandBusy else {
            actionMessage = "有命令正在执行，稍后再试"
            return
        }
        guard ble.isReady else {
            actionMessage = "戒指未连接，无法应用设置"
            return
        }
        commandBusy = true
        defer { commandBusy = false }
        await sendSettings()
    }

    /// 下发 5 项监测设置（心率/HRV/血氧/压力/体温）。单条失败不致命。
    /// quiet = true 时不写 actionMessage（同步流程内自动应用，避免刷屏）
    private func sendSettings(quiet: Bool = false) async {
        let s = LocalStore()
        func send(_ opcode: RingOpcode, _ payload: [UInt8]) async {
            _ = try? await commands.execute(
                opcode,
                payload: payload,
                timeout: 3,
                optionalResponse: true
            ) { AckParser() }
        }
        await send(.heartRateSetting, FrameCodec.heartRateSettingPayload(
            enabled: s.hrMonitorEnabled, intervalMinutes: s.hrIntervalMinutes))
        await send(.hrvEnable, FrameCodec.hrvSettingPayload(enabled: s.hrvEnabled))
        await send(.spo2Setting, FrameCodec.spo2SettingPayload(enabled: s.spo2Enabled))
        await send(.pressureSetting, FrameCodec.pressureSettingPayload(enabled: s.pressureEnabled))
        await send(.sugarLipidsSetting, FrameCodec.temperatureSettingPayload(enabled: s.temperatureEnabled))
        if !quiet {
            actionMessage = "监测设置已下发到戒指（心率间隔 \(s.hrIntervalMinutes) 分钟）"
        }
    }

    /// 找设备：让戒指震动（opcode 80，payload 55 AA）
    func findDevice() async {
        guard !commandBusy else {
            actionMessage = "有命令正在执行，稍后再试"
            return
        }
        guard ble.isReady else {
            actionMessage = "戒指未连接"
            return
        }
        commandBusy = true
        defer { commandBusy = false }
        _ = try? await commands.execute(
            .findDevice,
            payload: FrameCodec.findDevicePayload(),
            timeout: 3,
            optionalResponse: true
        ) { AckParser() }
        actionMessage = "已发送找设备指令（戒指应震动）"
    }

    // MARK: - 步数 / 压力

    /// 明细段 → 96 个 15 分钟槽
    private static func buildStepSlots(from segments: [StepsDetailParser.Segment]) -> [Int] {
        var slots = [Int](repeating: 0, count: 96)
        for seg in segments where seg.timeIndex >= 0 && seg.timeIndex < 96 {
            slots[seg.timeIndex] += seg.steps
        }
        return slots
    }

    /// 拉取某日压力历史（opcode 20，每次 50 条；满 50 条则以最后时间戳翻页继续）
    private func fetchPressure(dayOffset: Int) async -> [TimedValue] {
        let dayStart = DeviceTime.localMidnight(dayOffset: dayOffset)
        let dayStartUTC = Int(dayStart.timeIntervalSince1970)
        let dayEndUTC = dayStartUTC + 86400
        var cursor = DeviceTime.deviceSeconds(fromUTC: dayStartUTC)
        var out: [TimedValue] = []

        for _ in 0..<20 {
            guard let parsed = try? await commands.execute(
                .pressureHistory,
                payload: FrameCodec.pressureHistoryPayload(startDeviceSeconds: cursor),
                timeout: 15,
                makeParser: { PressureHistoryParser() }
            ) else { break }

            let recs = parsed.records
            if recs.isEmpty { break }

            for r in recs where r.utcSeconds >= dayStartUTC && r.utcSeconds < dayEndUTC && r.value > 0 {
                let minute = (r.utcSeconds - dayStartUTC) / 60
                if minute >= 0, minute < 1440 {
                    out.append(TimedValue(minute: minute, value: Double(r.value)))
                }
            }

            // 终止符或不足 50 条 = 该日拉完
            if recs.count < 50 { break }
            guard let last = recs.last else { break }
            // 已越过当日 / 无进展保护
            if last.utcSeconds >= dayEndUTC { break }
            let next = DeviceTime.deviceSeconds(fromUTC: last.utcSeconds) + 1
            if next <= cursor { break }
            cursor = next
        }
        return out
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
