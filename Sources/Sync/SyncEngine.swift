import Foundation
import UIKit

// MARK: - 同步编排（规格 §6）
// 时序：校时(1) → 下发监测设置(22/56/44/54/58) → 数据分布(70) → 睡眠大数据(action 39/62)
// → 按 dayOffset 补拉 心率(21)/HRV(57)/步数明细(67)/压力序列(55) → 今日步数(72) → 电量(3)
// 然后本地落盘 + 写 Apple 健康 + 上传 Intervals.icu。命令严格串行（逐条 await）。
@MainActor
final class SyncEngine: ObservableObject {
    /// AppIntent / 快捷指令等非 SwiftUI 入口拿当前实例（start() 时置位）
    static var active: SyncEngine?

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
    /// 同步过程中的非致命告警（例如体温串口未就绪），结束时汇总显示
    private var legacyWarning: String?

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
    /// 夜间 HRV 巡测
    private var patrolTimer: Timer?
    private var lastNightSessionAt: Date?

    /// 启动：接线回调、请求健康授权、启动 BLE；启动后自动同步一次（节流 10 分钟）
    func start() {
        guard !started else { return }
        started = true
        Self.active = self
        LocalStore.migrateIfNeeded()
        store = LocalStore()
        DevicePushMonitor.shared.attach(ble)
        records = recordStore.load()
        // 旁观帧驱动夜间巡测：戒指每分钟一帧状态心跳（0C 63 01），
        // 每帧都检查一次巡测调度（后台靠它唤醒，Timer 只作前台兜底）
        ble.onAuxFrame = { [weak self] _ in
            Task { @MainActor in self?.auxTick() }
        }
        nightSamples = store.nightHRVSamples
        lastNightSessionAt = nightSamples.last?.t
        ble.onStateChange = { [weak self] s in
            Task { @MainActor in
                guard let self else { return }
                self.bleState = s
                // 测量中断线清理：避免 measuring 残留阻塞后续同步/夜间巡测
                if s != .ready {
                    self.measuring = false
                    self.realTimeHR = nil
                    self.stopManualTemperature(sendStop: false)
                }
                // 连接就绪后自动同步一次（同样节流，避免反复触发）
                if s == .ready { self.autoSync() }
            }
        }
        ble.start()
        lastSync = store.lastSyncDate
        scheduleAutoRefresh()
        scheduleNightPatrol()
        Task {
            // 健康授权失败不阻塞同步（写入时会再次报错）
            try? await health.requestAuthorization()
        }
        autoSync()
    }

    // MARK: - 自动同步（打开 App 即有数据，无须手动点）

    /// 自动同步入口（打开 App / 戒指连上 / 后台蓝牙唤醒）：
    /// 前台跑完整同步（距上次完整同步 < 10 分钟跳过）；
    /// 后台只快拉当日（命令少，趁系统给的执行窗口跑完，距上次任意同步 < 10 分钟跳过）
    private func autoSync() {
        guard !isSyncing, !commandBusy else { return }
        if UIApplication.shared.applicationState == .active {
            if let t = store.lastFullSyncDate, Date().timeIntervalSince(t) < 600 {
                return
            }
            Task { await syncNow() }
        } else {
            if let t = lastSync, Date().timeIntervalSince(t) < 600 {
                return
            }
            Task { await syncNow(quick: true) }
        }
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
                } else if !self.ble.userDisconnected {
                    // 断线了：触发重连（连上后 onStateChange→ready 会自动同步）；
                    // 用户主动断开时不自动回连，尊重断开操作
                    self.ble.recover()
                }
            }
        }
    }

    /// 手动/自动触发同步；quick = true 或 App 在后台时为"当日快拉"（命令量小，后台窗口内跑完），
    /// 后台快拉跳过睡眠大数据与设置下发（长任务留前台）；多天补拉仅完整同步做
    func syncNow(quick: Bool = false) async {
        guard !isSyncing, !commandBusy else { return }
        let quickMode = quick || UIApplication.shared.applicationState != .active
        isSyncing = true
        commandBusy = true
        legacyWarning = nil
        defer {
            isSyncing = false
            commandBusy = false
        }

        do {
            // 1. 连接（未连接则等待扫描+连接完成；后台窗口短，快拉给短超时）
            if !ble.isReady {
                phase = .syncing("正在连接戒指…")
                ble.start()
                try await waitUntilReady(timeout: quickMode ? 10 : 30)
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

            // 3. 下发监测设置（失败不致命；完整同步自动应用设置页配置，快拉跳过省命令）
            if !quickMode {
                await sendSettings(quiet: true)
            }

            // 4. 数据分布：判断哪些 dayOffset 有数据。
            // 查询失败不中断同步——按"每天都有数据"处理（无数据的天会返回空/终止符），
            // 保证断流后重连仍能补到数据；快拉只有今天，跳过这一步省一条命令
            let distribution: DistributionParser
            if quickMode {
                distribution = DistributionParser.allData()
            } else {
                phase = .syncing("查询数据分布…")
                distribution = (try? await commands.execute(
                    .dataDistribution,
                    timeout: 5
                ) { DistributionParser() }) ?? DistributionParser.allData()
            }

            let days = quickMode ? 1 : store.backfillDays
            var summaries: [DaySummary] = []

            // 5. 睡眠：大数据通道一次拉回全部存档天（action 39 正常睡眠 + 62 小睡），
            // 按"醒来日 dayOffset"归组。长任务只在前台完整同步做；
            // 快拉跳过（合并落盘时保留旧睡眠块，见 RecordStore.merge）
            var sleepByWakeDay: [Int: [SleepBlock]] = [:]
            var spo2ByDay: [Int: [TimedValue]] = [:]
            var tempByDay: [Int: [TimedValue]] = [:]
            if !quickMode {
                phase = .syncing("同步睡眠…")
                sleepByWakeDay = await fetchSleepBigData(daysBack: max(1, days))
                phase = .syncing("同步血氧/体温…")
                spo2ByDay = await fetchLegacySpo2()
                tempByDay = await fetchTemperature()
            }

            // 6. 按天补拉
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

                    // 压力序列：opcode 55（30 分钟一格，真机验证通道）
                    pressure = await fetchPressure(dayOffset: d)
                }

                // 睡眠块：按"醒来日"归组（跨午夜睡眠整段归属唤醒日）
                let blocks = Self.merge(sleepByWakeDay[d] ?? [])

                var summary = DaySummary(
                    dayOffset: d,
                    dayStart: DeviceTime.localMidnight(dayOffset: d),
                    heartRate: hr,
                    hrv: hrv,
                    sleepBlocks: blocks,
                    battery: nil,
                    steps: stepSlots.map { $0.reduce(0, +) },
                    stepSlots: stepSlots,
                    spo2: spo2ByDay[d] ?? [],
                    pressure: pressure,
                    temperature: tempByDay[d] ?? []
                )

                // 今日总步数（opcode 72）：明细求和为 0 时兜底
                if d == 0, (summary.steps ?? 0) == 0 {
                    let today = (try? await commands.execute(
                        .stepsToday,
                        timeout: 5
                    ) { StepsTodayParser() })?.result
                    if let total = today?.totalSteps, total > 0 {
                        summary.steps = total
                    }
                }

                summaries.append(summary)
            }

            // 7. 电量
            phase = .syncing("读取电量…")
            if let bat = try? await commands.execute(.battery, timeout: 5) { BatteryParser() } {
                battery = bat.level
            }

            // 8. 本地落盘 + 发布
            records = recordStore.upsert(summaries)

            // 9. 输出：Apple 健康 + Intervals.icu（失败聚合提示，不再静默吞掉）
            phase = .syncing("写入 Apple 健康…")
            var hkFailed = 0
            for s in summaries {
                do { try await health.write(summary: s) } catch { hkFailed += 1 }
            }

            var ivFailed = 0
            let key = store.apiKey
            // 设置页可关闭 Intervals 自动上传；关闭时本地与 Apple 健康仍照常写入。
            if store.intervalsAutoSyncEnabled && !key.isEmpty {
                phase = .syncing("上传 Intervals.icu…")
                let client = IntervalsClient(apiKey: key, athleteId: store.athleteId)
                // 上传合并后的记录（快拉的空睡眠字段已由 RecordStore.merge 保留旧值，
                // 避免把 sleepSecs 覆盖成 0）；PUT 走后台会话，App 挂起后系统也会发完。
                // HRV 优先用夜间巡测当日会话中位数（更准），无巡测样本回落固件历史均值
                for s in summaries {
                    let merged = records.first { $0.wellnessDate == s.wellnessDate } ?? s
                    let nightHRV = Self.nightHRVOverride(
                        forWellnessDate: merged.wellnessDate, samples: nightSamples, records: records)
                    do { try await client.upload(summary: merged, nightHRV: nightHRV) } catch { ivFailed += 1 }
                }
            }

            store.lastSyncDate = Date()
            if !quickMode {
                store.lastFullSyncDate = Date()
            }
            lastSync = Date()
            firmware = ble.firmware
            phase = .done
            var messages: [String] = []
            if hkFailed > 0 || ivFailed > 0 {
                messages.append("同步完成，但有 \(hkFailed) 次 Apple 健康写入、\(ivFailed) 次 Intervals 上传失败；下次同步会自动重试。")
            }
            if let warning = legacyWarning {
                messages.append(warning)
            }
            if !messages.isEmpty {
                actionMessage = messages.joined(separator: "；")
            }
        } catch {
            phase = .failed(Self.describe(error))
        }
    }

    /// 独立重拉体温：不依赖完整同步节流，直接读串口并覆盖本地体温字段。
    func refreshTemperatureOnly() async {
        guard !commandBusy else {
            actionMessage = "有命令正在执行，稍后再试"
            return
        }
        guard ble.isReady else {
            actionMessage = "戒指未连接，无法重拉体温"
            return
        }
        commandBusy = true
        isSyncing = true
        legacyWarning = nil
        phase = .syncing("重拉体温…")
        defer {
            commandBusy = false
            isSyncing = false
            phase = .done
        }
        let byDay = await fetchTemperature()
        guard !byDay.isEmpty else {
            actionMessage = legacyWarning ?? "体温重拉失败：戒指未返回历史帧"
            return
        }
        var all = records
        var total = 0
        for d in 0..<7 {
            guard let values = byDay[d], !values.isEmpty else { continue }
            total += values.count
            let dayStart = DeviceTime.localMidnight(dayOffset: d)
            let key = DaySummary.dateFormatter.string(from: dayStart)
            if let i = all.firstIndex(where: { $0.wellnessDate == key }) {
                all[i].temperature = values
            } else {
                all.append(DaySummary(
                    dayOffset: d,
                    dayStart: dayStart,
                    heartRate: nil,
                    hrv: nil,
                    sleepBlocks: [],
                    battery: nil,
                    steps: nil,
                    stepSlots: nil,
                    spo2: [],
                    pressure: [],
                    temperature: values
                ))
            }
        }
        records = recordStore.upsert(all)
        let todayCount = byDay[0]?.count ?? 0
        actionMessage = "体温已重拉：\(byDay.count) 天，共 \(total) 点，今日 \(todayCount) 点"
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

    // MARK: - 闹钟（opcode 36 读 / 35 写）

    enum AlarmError: Error, LocalizedError {
        case busy
        case notConnected
        case unsupported

        var errorDescription: String? {
            switch self {
            case .busy: return "有命令正在执行，稍后再试"
            case .notConnected: return "戒指未连接"
            case .unsupported: return "设备不支持闹钟命令或读取失败"
            }
        }
    }

    /// 读戒指闹钟：按索引 0..<8 逐个读（opcode 36），设备报错/无应答即停。
    /// 空槽位会被设备回全零记录，由调用方过滤。
    func readAlarms() async throws -> [RingAlarm] {
        guard !commandBusy else { throw AlarmError.busy }
        guard ble.isReady else { throw AlarmError.notConnected }
        commandBusy = true
        defer { commandBusy = false }

        var out: [RingAlarm] = []
        var firstError: Error?
        for index in 0..<8 {
            do {
                let parser = try await commands.execute(
                    .readAlarm,
                    payload: FrameCodec.readAlarmPayload(index: index),
                    timeout: 2,
                    makeParser: { AlarmParser() }
                )
                if let alarm = parser.result {
                    out.append(alarm)
                }
            } catch let error as CommandClient.CommandError {
                // 首槽即设备错误（如 0xEE）→ 不支持；后续槽报错视为槽位越界，正常结束
                if index == 0, case .deviceError = error {
                    throw AlarmError.unsupported
                }
                firstError = error
                break
            } catch {
                firstError = error
                break
            }
        }
        if out.isEmpty, let error = firstError {
            if error is CommandClient.CommandError { throw AlarmError.unsupported }
            throw error
        }
        return out
    }

    /// 写一个闹钟槽位（opcode 35）。删除语义 = 写成"关闭 + 清空"
    func saveAlarm(_ alarm: RingAlarm) async throws {
        guard !commandBusy else { throw AlarmError.busy }
        guard ble.isReady else { throw AlarmError.notConnected }
        commandBusy = true
        defer { commandBusy = false }
        _ = try await commands.execute(
            .setAlarm,
            payload: FrameCodec.setAlarmPayload(alarm),
            timeout: 3,
            makeParser: { AckParser() }
        )
    }

    // MARK: - 消息推送（opcode 114，NO_ACK，jadx PushMsgUintReq / RingBleRemindersPush）

    /// 推送一条消息到戒指（自动分包，每帧 ≤11 字节文本）。
    /// 无应答命令：只写不监听；与同步互斥（commandBusy）防 onNotification 冲突。
    func pushMessage(type: FrameCodec.PushMsgType, text: String) async throws {
        guard !commandBusy else { throw AlarmError.busy }
        guard ble.isReady else { throw AlarmError.notConnected }
        commandBusy = true
        defer { commandBusy = false }

        let packets = FrameCodec.pushMessagePackets(type: type, text: text)
        for (i, chunk) in packets.enumerated() {
            let payload = FrameCodec.pushMessagePayload(
                type: type, packetIndex: i + 1, totalPackets: packets.count, chunk: chunk)
            try commands.sendNoAck(.pushMessage, payload: payload)
            // 官方 App 连发帧之间有间隔；给 BLE 队列留出时间
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    // MARK: - 实时心率测量（opcode 30：payload[0]=1 开始 / 0 停止；流帧 payload[0]=状态、payload[1]=BPM）
    // 实测依据：RealTimeHeartRate(commandType=1) req opcode 30（dex 真机验证），
    // 响应流也是 opcode 30 推送（RealTimeHeartRateRsp.c()==0 正常，f()=BPM）。
    // 持续流不走 CommandClient（它占 onNotification 到单条命令完成）；
    // 测量期间独占 onNotification，且与同步互斥（commandBusy）。

    @Published var realTimeHR: Int?
    private var measuring = false

    func startRealTimeHR() {
        guard ble.isReady, !commandBusy, !hrvMeasuring, !measuring, !tempMeasuring else { return }
        measuring = true
        realTimeHR = nil
        ble.onNotification = { [weak self] data in
            guard let self, data.count == 16, data[0] & 0x7F == 30 else { return }
            let payload = [UInt8](data[1...14])
            guard payload[0] == 0, payload[1] > 0 else { return }
            Task { @MainActor in
                self.realTimeHR = Int(payload[1])
            }
        }
        ble.send(FrameCodec.encodeRequest(opcode: .realTimeHeartRate, payload: [1]))
    }

    func stopRealTimeHR() {
        guard measuring else { return }
        measuring = false
        ble.onNotification = nil
        realTimeHR = nil
        if ble.isReady {
            ble.send(FrameCodec.encodeRequest(opcode: .realTimeHeartRate, payload: [0]))
        }
    }

    // MARK: - 手动体温测量（opcode 105/106，type 11；原生 manualMeasureTemperature）
    // 开始 [11,0x25] → 戒指约 30 秒后回报 [11][0][原始偏移]；
    // 原始偏移 + 200 = 0.1℃（例：162 → 36.2℃）。测量期间独占通知通道，与同步/HRV/实时心率互斥。

    @Published var realTimeTemp: Double?
    @Published var tempMeasuring = false
    @Published var tempSessionEndsAt: Date?
    @Published var tempLastResult: String?
    private var tempStopTask: Task<Void, Never>?

    func startManualTemperature() {
        guard ble.isReady, !commandBusy, !hrvMeasuring, !measuring, !tempMeasuring else { return }
        tempMeasuring = true
        realTimeTemp = nil
        tempLastResult = nil
        tempSessionEndsAt = Date().addingTimeInterval(30)
        commandBusy = true
        ble.onNotification = { [weak self] data in
            guard let self, data.count == 16 else { return }
            let opcode = data[0] & 0x7F
            guard opcode == 105 || opcode == 106 else { return }
            let payload = [UInt8](data[1...14])
            guard let parsed = FrameCodec.parseManualTemperatureFrame(payload),
                  parsed.status == 0, let value = parsed.temperature else { return }
            Task { @MainActor in
                self.realTimeTemp = value
                self.tempLastResult = String(format: "测量完成：%.1f℃", value)
                self.stopManualTemperature(sendStop: true)
            }
        }
        ble.send(FrameCodec.encodeRequest(
            opcode: .startHeartRate,
            payload: FrameCodec.startManualTemperaturePayload()
        ))
        tempStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.tempMeasuring else { return }
                self.tempLastResult = "测量超时，未收到体温结果；请确认戒指已佩戴后重试"
                self.stopManualTemperature(sendStop: true)
            }
        }
    }

    func stopManualTemperature(sendStop: Bool = true) {
        guard tempMeasuring else { return }
        tempMeasuring = false
        tempSessionEndsAt = nil
        tempStopTask?.cancel()
        tempStopTask = nil
        ble.onNotification = nil
        commandBusy = false
        if sendStop, ble.isReady {
            ble.send(FrameCodec.encodeRequest(
                opcode: .stopHeartRate,
                payload: FrameCodec.stopManualTemperaturePayload()
            ))
        }
    }

    // MARK: - HRV 测量会话（opcode 105/106，type 10；规格 §5.8 ★ 真机验证 2026-12-05）
    // START [10,0] → 戒指以 ~0.5s/帧推流（[10][状态][HRV lo][HRV hi][?][RR lo][RR hi]，
    // RR = 逐搏间期 ms，60000/RR 即实时心率），~54s 算出最终 HRV（通常仅 1 帧）后停止推流；
    // 未佩戴时 START 被拒（status=1）。会话结束条件：报值后静默 5s / 流静默 10s / 到上限。
    // 与实时心率同为持续流：独占 onNotification、commandBusy 与同步互斥。

    struct HRVStreamPoint: Identifiable {
        let id = UUID()
        let t: Date
        let v: Int
    }

    /// 会话时长上限（与官方 F7 定时 80_000ms 一致；实测戒指 ~54s 算完即停止推流。
    /// 高精度模式 150 秒 = 容忍迟到的值，非延长测量本身）
    static let hrvSessionDuration: TimeInterval = 80
    static let hrvPreciseDuration: TimeInterval = 150

    @Published var hrvLive: Int?
    /// 测量期实时心率（由 RR 间期换算，真机验证 [5..6] = RR ms）
    @Published var hrvLiveBPM: Int?
    @Published var hrvMeasuring = false
    /// 当前会话是否夜间巡测发起（UI 退出时不得打断夜间会话）
    @Published private(set) var hrvSessionIsNight = false
    /// 当前会话流式样本（UI 曲线：HRV 值 + RR-BPM）
    @Published var hrvStream: [HRVStreamPoint] = []
    /// 当前会话结束时刻（倒计时用）
    @Published var hrvSessionEndsAt: Date?
    /// 最近一次会话结果说明
    @Published var hrvLastResult: String?
    /// 夜间巡测样本（最近 7 天）
    @Published var nightSamples: [LocalStore.NightHRVPoint] = []

    private var hrvSessionStart: Date?
    private var hrvStopTask: Task<Void, Never>?
    private var hrvNightMode = false
    /// 会话上限（高精度模式放宽，等待迟到的值；戒指自身 ~54s 即算完并停止推流）
    private var hrvActiveDuration: TimeInterval = hrvSessionDuration
    /// 会话真实结束条件：报出值后静默 5 秒 / 或流静默 10 秒 / 或到上限
    private var hrvLastFrameAt: Date?
    private var hrvSilenceWatch: Task<Void, Never>?

    /// 发起一次 HRV 测量会话（手动页 onAppear / 夜间巡测）。
    /// 真机行为（2026-12-05 验证）：START 后 ~0.5s/帧持续推流（[5..6] = RR 间期实时更新），
    /// ~54s 算出最终 HRV（[2..3]，通常只报 1 次）后自行停止推流；80s 只是上限。
    /// 会话结束条件：报值后静默 5s / 流静默 10s / 到上限。
    func startHRVMeasure(nightMode: Bool = false) {
        guard ble.isReady, !commandBusy, !hrvMeasuring, !measuring, !tempMeasuring else { return }
        hrvMeasuring = true
        hrvNightMode = nightMode
        hrvSessionIsNight = nightMode
        hrvActiveDuration = (nightMode && LocalStore().nightPatrolPrecise) ? Self.hrvPreciseDuration : Self.hrvSessionDuration
        hrvLive = nil
        hrvLiveBPM = nil
        hrvStream = []
        hrvSessionStart = Date()
        hrvLastFrameAt = nil
        hrvSessionEndsAt = Date().addingTimeInterval(hrvActiveDuration)
        commandBusy = true
        ble.onNotification = { [weak self] data in
            guard let self, data.count == 16 else { return }
            let opcode = data[0] & 0x7F
            // 流帧 = opcode 105 明文（真机验证）；兼容 106/30 以防固件差异
            guard opcode == 105 || opcode == 106 || opcode == 30 else { return }
            let payload = [UInt8](data[1...14])
            guard let f = FrameCodec.parseHRVMeasureFrame(payload), f.status == 0 else { return }
            let t = Date()
            let value = f.value
            let rr = f.rrMillis
            Task { @MainActor in
                self.hrvLastFrameAt = t
                if rr > 300, rr < 1500 {
                    self.hrvLiveBPM = Int((60000.0 / Double(rr)).rounded())
                }
                if value > 0 {
                    self.hrvStream.append(HRVStreamPoint(t: t, v: value))
                    self.hrvLive = value
                }
            }
        }
        ble.send(FrameCodec.encodeRequest(opcode: .startHeartRate, payload: FrameCodec.startHRVMeasurePayload()))
        hrvStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(hrvActiveDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.finishHRVSession(sendStop: true) }
        }
        // 静默看门狗：报值后 5s 或流静默 10s → 提前收尾（不等上限）
        hrvSilenceWatch?.cancel()
        hrvSilenceWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.hrvMeasuring else { return }
                guard let last = self.hrvLastFrameAt else { continue }
                let silent = Date().timeIntervalSince(last)
                let gotValue = !self.hrvStream.isEmpty
                if silent >= (gotValue ? 5 : 10) {
                    self.finishHRVSession(sendStop: true)
                    return
                }
            }
        }
    }

    /// 提前结束会话（手动页离开 / 会话到时）
    func stopHRVMeasure() {
        guard hrvMeasuring else { return }
        finishHRVSession(sendStop: true)
    }

    private func finishHRVSession(sendStop: Bool) {
        guard hrvMeasuring else { return }
        hrvMeasuring = false
        hrvSessionIsNight = false
        hrvStopTask?.cancel()
        hrvStopTask = nil
        hrvSilenceWatch?.cancel()
        hrvSilenceWatch = nil
        hrvSessionEndsAt = nil

        if sendStop, ble.isReady {
            let last = hrvLive ?? 0
            ble.send(FrameCodec.encodeRequest(
                opcode: .stopHeartRate,
                payload: FrameCodec.stopHRVMeasurePayload(lastValue: last)
            ))
        }
        ble.onNotification = nil
        commandBusy = false

        // 真机行为：戒指在会话尾声报 1 次（偶尔多次）最终 HRV 值——有值即有效，
        // 多次取中位数；无值 = 测量失败（未佩戴/松脱时 START 即被拒）
        let frames = hrvStream
        hrvStream = []
        guard let start = hrvSessionStart, !frames.isEmpty else {
            hrvLastResult = "未收到有效测量数据（确认戒指已戴上、贴合后重试）"
            hrvSessionStart = nil
            hrvLiveBPM = nil
            return
        }
        hrvSessionStart = nil
        let sorted = frames.map(\.v).sorted()
        let median = Double(sorted[sorted.count / 2])
        let windowStart = frames.first!.t
        let windowEnd = max(frames.last!.t, windowStart.addingTimeInterval(1))
        let bpm = hrvLiveBPM.map { "\($0) BPM" } ?? "HR 未知"

        guard median >= 10, median <= 200 else {
            hrvLastResult = "测量值异常（\(Int(median)) ms），已丢弃"
            hrvLiveBPM = nil
            return
        }

        let point = LocalStore.NightHRVPoint(t: windowStart, v: median, frames: frames.count)
        if hrvNightMode || store.isNightWindow() {
            nightSamples.append(point)
            store.nightHRVSamples = nightSamples
            // 写盘时做了 7 天裁剪，回读保持内存与持久化一致
            nightSamples = store.nightHRVSamples
            lastNightSessionAt = point.t
        }
        hrvNightMode = false
        hrvLive = Int(median)
        hrvLastResult = "\(Int(median)) ms（\(bpm)，\(windowStart.formatted(date: .omitted, time: .shortened))）"

        Task {
            try? await health.writeNightHRV(
                start: windowStart, end: windowEnd, valueMillis: median, frames: frames.count)
        }
    }

    // MARK: - 夜间 HRV 巡测（睡眠窗内定时测量，弥补固件小时级 HRV 采样）

    /// 巡测设置变化后调用（设置页 onChange）
    func scheduleNightPatrol() {
        patrolTimer?.invalidate()
        patrolTimer = nil
        guard LocalStore().nightPatrolEnabled else { return }
        // 前台兜底 tick（后台主要靠每分钟帧驱动）
        patrolTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.patrolTick() }
        }
        patrolTimer?.tolerance = 10
    }

    /// 每条通知帧到达：先做 HRV 会话墙钟到期检查，再走巡测调度。
    /// App 被挂起时 Task.sleep 时钟冻结，stop 命令会被推迟到唤醒后；
    /// 戒指仍在推帧（onAuxFrame 会触发），首帧到达即按墙钟立即收尾。
    private func auxTick() {
        if hrvMeasuring, let ends = hrvSessionEndsAt, Date() >= ends {
            finishHRVSession(sendStop: true)
            return
        }
        patrolTick()
    }

    /// 每分钟帧 / Timer 到点：检查是否该起一次夜间会话（幂等）
    private func patrolTick() {
        let cfg = LocalStore()
        guard cfg.nightPatrolEnabled, inPatrolWindow(cfg) else { return }
        guard ble.isReady else { return }
        guard !isSyncing, !commandBusy, !hrvMeasuring, !measuring else { return }
        if let last = lastNightSessionAt,
           Date().timeIntervalSince(last) < TimeInterval(cfg.nightPatrolInterval * 60 - 30) {
            return
        }
        startHRVMeasure(nightMode: true)
    }

    private static func minuteOfDay(_ date: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    private static func medianInt(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        return s[s.count / 2]
    }

    /// 跟随睡眠监测：用最近 7 天真实入睡/醒来时间的中位数推断巡测窗口。
    /// 前后各放宽 20 分钟，避免睡眠记录尚未同步时错过入睡段；无历史睡眠时返回 nil 回退手动窗口。
    private func effectiveNightWindow() -> (start: Int, end: Int)? {
        let cfg = LocalStore()
        guard cfg.nightPatrolFollowSleep else { return nil }
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        let recent = records.filter { $0.dayStart >= cutoff }
        let starts = recent.compactMap { s -> Int? in
            let blocks = s.sleepBlocks.filter { $0.stage != .awake }
            guard let first = blocks.min(by: { $0.start < $1.start }) else { return nil }
            return Self.minuteOfDay(first.start)
        }
        let ends = recent.compactMap { s -> Int? in
            let blocks = s.sleepBlocks.filter { $0.stage != .awake }
            guard let last = blocks.max(by: { $0.end < $1.end }) else { return nil }
            return Self.minuteOfDay(last.end)
        }
        guard let sm = Self.medianInt(starts), let em = Self.medianInt(ends), sm != em else { return nil }
        let start = (sm - 20 + 1440) % 1440
        let end = (em + 20 + 1440) % 1440
        return (start, end)
    }

    private func inPatrolWindow(_ cfg: LocalStore) -> Bool {
        if let w = effectiveNightWindow() {
            let cur = Self.minuteOfDay(Date())
            return w.start <= w.end
                ? (cur >= w.start && cur < w.end)
                : (cur >= w.start || cur < w.end)
        }
        return cfg.isNightWindow()
    }

    // MARK: - 夜间巡测样本归属（Intervals wellness 上传用）

    /// 巡测样本 → wellness 日期（醒来日约定，与睡眠块归约一致）：
    /// 12 点前的样本算当天（后半夜），12 点后算次日（前夜入睡段）
    static func wellnessDate(of point: LocalStore.NightHRVPoint) -> String {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: point.t)
        let base = cal.startOfDay(for: point.t)
        let day = hour >= 12 ? cal.date(byAdding: .day, value: 1, to: base) ?? base : base
        return DaySummary.dateFormatter.string(from: day)
    }

    /// 某天真实睡眠块内匹配的夜间 HRV 样本（按时间正序）。
    /// 睡眠记录缺失时回退到按 12 点归属的旧口径，保证首次使用仍有数据。
    static func sleepHRVSamples(forWellnessDate date: String,
                                samples: [LocalStore.NightHRVPoint],
                                records: [DaySummary]) -> [LocalStore.NightHRVPoint] {
        let candidates = samples.filter { wellnessDate(of: $0) == date }.sorted { $0.t < $1.t }
        guard let summary = records.first(where: { $0.wellnessDate == date }),
              !summary.sleepBlocks.isEmpty else { return candidates }
        let inSleep = candidates.filter { p in
            summary.sleepBlocks.contains { block in
                block.stage != .awake && p.t >= block.start && p.t < block.end
            }
        }
        return inSleep.isEmpty ? candidates : inSleep
    }

    /// 当日夜间巡测有效会话的中位数（毫秒）；只取睡眠块内样本，无样本返回 nil
    static func nightHRVOverride(forWellnessDate date: String,
                                 samples: [LocalStore.NightHRVPoint],
                                 records: [DaySummary]) -> Double? {
        let vals = sleepHRVSamples(forWellnessDate: date, samples: samples, records: records).map(\.v).sorted()
        guard !vals.isEmpty else { return nil }
        return vals[vals.count / 2]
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

    /// 拉取某日压力序列（opcode 55，PressureReq/PressureRsp）：
    /// 一次应答 30 分钟一格（interval 以头包为准），槽 n 时刻 = 当日 0 点 + n × interval 分钟
    private func fetchPressure(dayOffset: Int) async -> [TimedValue] {
        guard let parsed = try? await commands.execute(
            .pressureSeries,
            payload: FrameCodec.pressureSeriesPayload(dayOffset: dayOffset),
            timeout: 15,
            makeParser: { PressureSeriesParser() }
        ) else { return [] }

        var out: [TimedValue] = []
        for (slot, v) in parsed.result.slots.enumerated() where v > 0 {
            let minute = slot * parsed.result.intervalMin
            if minute >= 0, minute < 1440 {
                out.append(TimedValue(minute: minute, value: Double(v)))
            }
        }
        return out
    }

    // MARK: - 睡眠（大数据通道，规格 §2.5/§5.5）

    /// 睡眠大数据一次请求拿回全部存档天（action 39 正常睡眠 + 62 小睡）。
    /// 返回 [醒来日 dayOffset: 睡眠块]（跨午夜睡眠整段归属唤醒日）。
    private func fetchSleepBigData(daysBack: Int) async -> [Int: [SleepBlock]] {
        // 串口特征与命令特征分别发现，等一小会儿它们就绪
        for _ in 0..<15 where !ble.isSerialReady {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard ble.isReady, ble.isSerialReady else { return [:] }

        let collector = SerialFrameCollector()
        ble.onSerialNotification = { data in collector.feed(data) }
        defer { ble.onSerialNotification = nil }

        ble.sendSerial(LargeDataCodec.encodeFrame(
            action: 39,
            payload: LargeDataCodec.sleepPayload(daysBack: daysBack)
        ))
        let frames = await collector.wait(timeout: 20)

        var out: [Int: [SleepBlock]] = [:]
        for frame in frames {
            // 39 = 正常睡眠，62 = 小睡，布局相同（LargeDataHandler.q0/o0）
            let bytes = Array(frame)
            guard bytes.count > 7 else { continue }
            let action = Int(bytes[1])
            guard action == 39 || action == 62 else { continue }
            for day in SleepBigDataParser.parse(frame) {
                let blocks = Self.sleepBlocks(for: day)
                guard !blocks.isEmpty, let end = blocks.last?.end else { continue }
                let cal = Calendar.current
                let wakeDayStart = cal.startOfDay(for: end)
                let todayStart = cal.startOfDay(for: Date())
                let offset = cal.dateComponents([.day], from: wakeDayStart, to: todayStart).day ?? 0
                guard offset >= 0, offset < 32 else { continue }
                out[offset, default: []].append(contentsOf: blocks)
            }
        }
        return out
    }

    // MARK: - 血氧/体温（legacy 历史事件格式，规格 §5.7 真机结论）

    /// 血氧历史（action 42）→ [dayOffset: 小时级血氧序列]
    private func fetchLegacySpo2() async -> [Int: [TimedValue]] {
        guard let frames = await legacyRequest(action: 42) else { return [:] }
        var out: [Int: [TimedValue]] = [:]
        for frame in frames {
            let bytes = [UInt8](frame)
            guard bytes.count > 6, bytes[1] == 42 else { continue }
            for block in LegacyHistoryParser.parseBloodOxygen(frame) {
                let tvs = block.values.enumerated().compactMap { i, v -> TimedValue? in
                    v > 0 ? TimedValue(minute: i * 60, value: Double(v)) : nil
                }
                if !tvs.isEmpty {
                    out[block.dayIndex, default: []].append(contentsOf: tvs)
                }
            }
        }
        return out
    }

    /// 体温同步：真机验证本机 action119 全空、action37 有 4 天数据，故以 legacy 为主，
    /// action119 仅作为其他固件的兼容回退。
    private func fetchTemperature() async -> [Int: [TimedValue]] {
        let legacy = await fetchLegacyTemperature()
        if !legacy.isEmpty { return legacy }
        let interval = await fetchIntervalTemperature()
        if !interval.isEmpty { return interval }
        legacyWarning = "体温同步失败：戒指未返回 action37/action119 历史帧，请贴近戒指后重试"
        return [:]
    }

    /// action119 间隔体温：原生 LargeDataHandler.c1/G 主路径。
    /// 请求 payload=[dayIndex, packetIndex]；响应 packetCount=0 表示无数据，
    /// packetIndex < packetCount-1 时继续要下一包；值 = 2B LE / 100 ℃。
    private func fetchIntervalTemperature() async -> [Int: [TimedValue]] {
        var out: [Int: [TimedValue]] = [:]
        let days = min(max(1, store.backfillDays), 7)
        for day in 0..<days {
            var packetIndex = 0
            var rawValues: [Double] = []
            var interval = 30
            var sawFrame = false
            var guardCount = 0
            while packetIndex < 32 {
                let payload = Data([UInt8(day), UInt8(packetIndex)])
                let frames = await serialRequest(
                    action: 119,
                    payload: payload,
                    quietSeconds: 1.0,
                    timeout: 5,
                    attempts: 1
                )
                // 完全无帧：day0 判定设备不走 action119，立即回退 legacy，避免 7 天都等超时
                guard let frames = frames else {
                    if day == 0 { return [:] }
                    break
                }
                // 7B 空短帧是合法“当天无数据”，继续下一天
                guard let frame = frames.first(where: { $0.count >= 10 && $0[1] == 119 }),
                      let parsed = IntervalTemperatureParser.parse(frame) else { break }
                sawFrame = true
                interval = parsed.interval
                rawValues.append(contentsOf: parsed.values)
                if parsed.packetCount == 0 || parsed.packetIndex >= parsed.packetCount - 1 { break }
                packetIndex = parsed.packetIndex + 1
                guardCount += 1
                if guardCount > 16 { break }
            }
            guard sawFrame else { continue }
            let tvs = rawValues.enumerated().compactMap { i, v -> TimedValue? in
                guard v > 0, v < 50 else { return nil }
                return TimedValue(minute: i * interval, value: v)
            }
            if !tvs.isEmpty { out[day] = tvs }
        }
        return out
    }

    /// 体温历史（action 37 legacy fallback）→ [dayOffset: 30 分钟级体温序列]
    private func fetchLegacyTemperature() async -> [Int: [TimedValue]] {
        // 真机体温按 dayIndex=3→2→1→0 顺序连发，当天帧最后到达；
        // 不按静默收尾，必须等 day0 帧或 30 秒整体超时，否则只会拿到历史天。
        guard let frames = await legacyRequest(
            action: 37,
            timeout: 30,
            quietSeconds: 8,
            stopWhenDayZero: true
        ), !frames.isEmpty else { return [:] }
        var out: [Int: [TimedValue]] = [:]
        for frame in frames {
            let bytes = [UInt8](frame)
            guard bytes.count > 6, bytes[1] == 37 else { continue }
            let parsed = LegacyHistoryParser.parseTemperature(frame)
            let tvs = parsed.slots.enumerated().compactMap { i, v -> TimedValue? in
                v > 0 ? TimedValue(minute: i * parsed.interval, value: v) : nil
            }
            if !tvs.isEmpty {
                out[parsed.dayIndex, default: []].append(contentsOf: tvs)
            }
        }
        return out
    }

    /// 通用串口历史请求：发帧后按静默收尾收集整帧；可选多次重试。
    private func serialRequest(action: UInt8,
                               payload: Data,
                               quietSeconds: Double = 2.5,
                               timeout: TimeInterval = 15,
                               attempts: Int = 1,
                               stopWhenDayZero: Bool = false) async -> [Data]? {
        // 大数据串口特征通常晚于命令特征；最多等 10 秒，避免刚连上就静默放弃体温/血氧。
        for _ in 0..<50 where !ble.isSerialReady {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard ble.isReady, ble.isSerialReady else { return nil }
        var bestFrames: [Data] = []
        for attempt in 0..<attempts {
            let collector = SerialFrameCollector(
                expectedActions: [Int(action)],
                completeOnExpected: false,
                quietSeconds: quietSeconds,
                stopWhen: stopWhenDayZero ? { LegacyHistoryParser.isTemperatureDayZero($0) } : nil
            )
            ble.onSerialNotification = { data in collector.feed(data) }
            ble.sendSerial(LargeDataCodec.encodeFrame(action: action, payload: payload))
            let frames = await collector.wait(timeout: timeout)
            ble.onSerialNotification = nil
            if !frames.isEmpty {
                // 体温请求必须拿到 day0 才算成功；否则保留本轮结果，再试一次。
                if !stopWhenDayZero || frames.contains(where: { LegacyHistoryParser.isTemperatureDayZero($0) }) {
                    return frames
                }
                if frames.count > bestFrames.count { bestFrames = frames }
            }
            if attempt < attempts - 1 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        return bestFrames.isEmpty ? nil : bestFrames
    }

    /// legacy 历史请求：action37/42 固定 payload=[daysBack=3]，必要时重试一次。
    /// 体温(action37)可延长静默并要求 day0 帧，血氧(action42)保持原参数。
    private func legacyRequest(action: UInt8,
                               timeout: TimeInterval = 15,
                               quietSeconds: Double = 2.5,
                               stopWhenDayZero: Bool = false) async -> [Data]? {
        await serialRequest(
            action: action,
            payload: Data([0x03]),
            quietSeconds: quietSeconds,
            timeout: timeout,
            attempts: 2,
            stopWhenDayZero: stopWhenDayZero
        )
    }

    /// 天块 → 睡眠块序列：起始 = 当日 0 点 + 入睡分钟，逐段顺推；醒来 <= 入睡 表示跨午夜
    static func sleepBlocks(for day: SleepBigDay) -> [SleepBlock] {
        let midnight = DeviceTime.localMidnight(dayOffset: day.dayIndex)
        var t = midnight.addingTimeInterval(TimeInterval(day.startMin) * 60)
        var out: [SleepBlock] = []
        for (code, minutes) in day.segments {
            guard minutes > 0 else { continue }
            let end = t.addingTimeInterval(TimeInterval(minutes) * 60)
            out.append(SleepBlock(start: t, end: end, stage: SleepBigDataParser.stage(code)))
            t = end
        }
        return out
    }

    // MARK: - 睡眠块合并

    /// 合并相邻同分期块（间隔 < 1 分钟视为连续）
    private static func merge(_ blocks: [SleepBlock]) -> [SleepBlock] {
        let sorted = blocks.sorted { $0.start < $1.start }
        var out: [SleepBlock] = []
        for b in sorted {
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
