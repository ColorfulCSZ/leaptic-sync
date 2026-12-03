import Foundation

// MARK: - 同步数据模型

/// 单日心率：5 分钟栅格，288 槽（24h × 60 / 5min），0 = 无数据
struct DayHeartRateData: Codable {
    var dayOffset: Int
    var intervalMinutes: Int
    var slots: [Int]
}

/// 单日 HRV：288 槽，单位毫秒，0 = 无数据
struct DayHRVData: Codable {
    var dayOffset: Int
    var slots: [Int]
}

/// 带时刻的单点样本（血氧/压力/体温等）：minute = 当日第几分钟，value = 数值
struct TimedValue: Codable, Identifiable {
    var id: Int { minute }
    var minute: Int
    var value: Double
}

/// 睡眠分期（String 原始值，保证持久化解码稳定）
enum SleepStage: String, Codable {
    case deep
    case light
    case rem
    case awake
    case unspecified
}

/// 合并后的连续睡眠块
struct SleepBlock: Codable {
    var start: Date
    var end: Date
    var stage: SleepStage

    var duration: TimeInterval { end.timeIntervalSince(start) }
}

/// 单日汇总：写 HealthKit / 上传 Intervals.icu / UI 展示的输入
struct DaySummary {
    var dayOffset: Int
    /// 本地 0 点
    var dayStart: Date
    var heartRate: DayHeartRateData?
    var hrv: DayHRVData?
    var sleepBlocks: [SleepBlock]
    var battery: Int?
    /// 当日总步数（今日步数 opcode 72 或明细求和）
    var steps: Int?
    /// 15 分钟步数段（96 槽，来自 opcode 67）
    var stepSlots: [Int]?
    /// 血氧样本（历史曲线待下一批接入大数据通道）
    var spo2: [TimedValue]
    /// 压力样本（opcode 55 压力序列）
    var pressure: [TimedValue]
    /// 体温样本（历史曲线待下一批接入大数据通道）
    var temperature: [TimedValue]

    /// 睡眠总秒数（不含清醒段）
    var sleepingSeconds: Int {
        let s = sleepBlocks.reduce(0.0) { acc, b in
            b.stage == .awake ? acc : acc + b.duration
        }
        return Int(s.rounded())
    }

    /// 各分期时长（分钟）：深睡 / 浅睡 / REM / 清醒
    var sleepStageMinutes: (deep: Int, light: Int, rem: Int, awake: Int) {
        var deep = 0.0, light = 0.0, rem = 0.0, awake = 0.0
        for b in sleepBlocks {
            switch b.stage {
            case .deep: deep += b.duration
            case .light: light += b.duration
            case .rem: rem += b.duration
            case .awake: awake += b.duration
            case .unspecified: light += b.duration
            }
        }
        return (Int((deep / 60).rounded()), Int((light / 60).rounded()),
                Int((rem / 60).rounded()), Int((awake / 60).rounded()))
    }

    /// 睡眠窗口内平均心率
    var avgSleepingHR: Double? {
        guard let hr = heartRate, hr.intervalMinutes > 0 else { return nil }
        var sum = 0.0, n = 0
        for (i, bpm) in hr.slots.enumerated() where bpm > 0 {
            let t = dayStart.addingTimeInterval(TimeInterval(i * hr.intervalMinutes * 60))
            if sleepBlocks.contains(where: { $0.stage != .awake && t >= $0.start && t < $0.end }) {
                sum += Double(bpm); n += 1
            }
        }
        return n > 0 ? sum / Double(n) : nil
    }

    /// 全天非零 HRV 均值（毫秒）
    var avgHRV: Double? {
        guard let hrv = hrv else { return nil }
        let vals = hrv.slots.filter { $0 > 0 }
        guard !vals.isEmpty else { return nil }
        return Double(vals.reduce(0, +)) / Double(vals.count)
    }

    /// 睡眠期间估算 HRV（RMSSD-like，毫秒，仅 App 内展示、不写入健康/Intervals）。
    /// 原理：睡眠窗口内的等间隔心率点反推 RR = 60000/bpm，取相邻差分均方根。
    /// 注意：分钟级心率已经过设备平均化，估算值系统性偏低，只看趋势、不与真实 HRV 直接比较。
    var estimatedSleepHRV: Double? {
        let rrs = sleepRRIntervals
        guard rrs.count >= 6 else { return nil }
        var sum = 0.0
        for k in 0..<(rrs.count - 1) {
            let d = rrs[k + 1] - rrs[k]
            sum += d * d
        }
        return (sum / Double(rrs.count - 1)).squareRoot()
    }

    /// 睡眠窗口内的心率点 → RR 序列（毫秒）。跨午夜睡眠只统计当日 0 点以后的部分。
    var sleepRRIntervals: [Double] {
        guard let hr = heartRate, hr.intervalMinutes > 0 else { return [] }
        var rrs: [Double] = []
        for (i, bpm) in hr.slots.enumerated() where bpm > 0 {
            let t = dayStart.addingTimeInterval(TimeInterval(i * hr.intervalMinutes * 60))
            if sleepBlocks.contains(where: { $0.stage != .awake && t >= $0.start && t < $0.end }) {
                rrs.append(60000 / Double(bpm))
            }
        }
        return rrs
    }

    /// 睡眠期间心率点（详情页 / 卡片曲线用）
    static func sleepingHRPoints(_ s: DaySummary) -> [ChartPoint] {
        guard let hr = s.heartRate, hr.intervalMinutes > 0 else { return [] }
        var out: [ChartPoint] = []
        for (i, bpm) in hr.slots.enumerated() where bpm > 0 {
            let t = s.dayStart.addingTimeInterval(TimeInterval(i * hr.intervalMinutes * 60))
            if s.sleepBlocks.contains(where: { $0.stage != .awake && t >= $0.start && t < $0.end }) {
                out.append(ChartPoint(id: i, date: t, value: Double(bpm)))
            }
        }
        return out
    }

    /// 睡眠期间估算 HRV 滑动序列（窗口 = 连续 window 个睡眠内心率点的局部 RMSSD-like）
    static func sleepHRVEstimatePoints(_ s: DaySummary, window: Int = 5) -> [ChartPoint] {
        let pts = s.sleepRRIntervals
        guard pts.count >= window + 1 else { return [] }
        guard let hr = s.heartRate, hr.intervalMinutes > 0 else { return [] }
        // 重建时间戳（sleepRRIntervals 与心率槽一一对应，但为清晰起见独立扫描）
        var stamps: [Date] = []
        for (i, bpm) in hr.slots.enumerated() where bpm > 0 {
            let t = s.dayStart.addingTimeInterval(TimeInterval(i * hr.intervalMinutes * 60))
            if s.sleepBlocks.contains(where: { $0.stage != .awake && t >= $0.start && t < $0.end }) {
                stamps.append(t)
            }
        }
        var out: [ChartPoint] = []
        for i in 0...(pts.count - window) {
            let w = Array(pts[i..<(i + window)])
            var sum = 0.0
            for k in 0..<(w.count - 1) {
                let d = w[k + 1] - w[k]
                sum += d * d
            }
            let mid = stamps[i + window / 2]
            out.append(ChartPoint(id: i, date: mid, value: (sum / Double(w.count - 1)).squareRoot()))
        }
        return out
    }

    /// 心率统计：全天非零槽的均值 / 最高 / 最低
    var hrStats: (avg: Double, max: Int, min: Int)? {
        guard let hr = heartRate else { return nil }
        let vals = hr.slots.filter { $0 > 0 }
        guard let mx = vals.max(), let mn = vals.min() else { return nil }
        return (Double(vals.reduce(0, +)) / Double(vals.count), mx, mn)
    }

    /// 静息心率（参考 Apple 健康口径）：优先取睡眠窗口内心率均值；
    /// 无睡眠数据时取全天最低的 3 点滑动均值（平滑掉单点噪声），再退化为全天最低值
    var restingHR: Int? {
        if let v = avgSleepingHR { return Int(v.rounded()) }
        guard let hr = heartRate else { return nil }
        var best: Double?
        if hr.slots.count >= 3 {
            for i in 0...(hr.slots.count - 3) {
                let w = [hr.slots[i], hr.slots[i + 1], hr.slots[i + 2]]
                guard w.allSatisfy({ $0 > 0 }) else { continue }
                let avg = Double(w.reduce(0, +)) / 3
                if best == nil || avg < best! { best = avg }
            }
        }
        if let best { return Int(best.rounded()) }
        return hr.slots.filter { $0 > 0 }.min()
    }

    /// 压力均值
    var pressureAvg: Double? {
        let vals = pressure.map(\.value).filter { $0 > 0 }
        guard !vals.isEmpty else { return nil }
        return vals.reduce(0, +) / Double(vals.count)
    }

    /// Intervals.icu wellness 日期字段（yyyy-MM-dd，本地日期）
    var wellnessDate: String {
        DaySummary.dateFormatter.string(from: dayStart)
    }

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone.current
        return f
    }()
}

// MARK: - 持久化编解码（宽容解码：旧版本 JSON 缺字段给默认值，避免整体解码失败）
extension DaySummary: Codable {
    private enum CodingKeys: String, CodingKey {
        case dayOffset, dayStart, heartRate, hrv, sleepBlocks, battery
        case steps, stepSlots, spo2, pressure, temperature
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dayOffset = try c.decode(Int.self, forKey: .dayOffset)
        dayStart = try c.decode(Date.self, forKey: .dayStart)
        heartRate = try c.decodeIfPresent(DayHeartRateData.self, forKey: .heartRate)
        hrv = try c.decodeIfPresent(DayHRVData.self, forKey: .hrv)
        sleepBlocks = try c.decodeIfPresent([SleepBlock].self, forKey: .sleepBlocks) ?? []
        battery = try c.decodeIfPresent(Int.self, forKey: .battery)
        steps = try c.decodeIfPresent(Int.self, forKey: .steps)
        stepSlots = try c.decodeIfPresent([Int].self, forKey: .stepSlots)
        spo2 = try c.decodeIfPresent([TimedValue].self, forKey: .spo2) ?? []
        pressure = try c.decodeIfPresent([TimedValue].self, forKey: .pressure) ?? []
        temperature = try c.decodeIfPresent([TimedValue].self, forKey: .temperature) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(dayOffset, forKey: .dayOffset)
        try c.encode(dayStart, forKey: .dayStart)
        try c.encodeIfPresent(heartRate, forKey: .heartRate)
        try c.encodeIfPresent(hrv, forKey: .hrv)
        try c.encode(sleepBlocks, forKey: .sleepBlocks)
        try c.encodeIfPresent(battery, forKey: .battery)
        try c.encodeIfPresent(steps, forKey: .steps)
        try c.encodeIfPresent(stepSlots, forKey: .stepSlots)
        try c.encode(spo2, forKey: .spo2)
        try c.encode(pressure, forKey: .pressure)
        try c.encode(temperature, forKey: .temperature)
    }
}

// MARK: - 闹钟（opcode 36 读 / 35 写，对应 AlarmEntity）

/// 戒指闹钟。weekMask：bit0..6 = 周一..周日
///（排列依据 ReadAlarmRsp 的 bArr[4+i] 与 AlarmEntity.enableTheWeek(i)，星期起始待真机核对）
struct RingAlarm: Identifiable, Equatable {
    var index: Int
    var enabled: Bool
    var hour: Int
    var minute: Int
    var weekMask: UInt8

    var id: Int { index }

    /// 重复描述："仅一次 / 每天 / 工作日 / 周末 / 周X、周Y"
    var repeatText: String {
        if weekMask == 0 { return "仅一次" }
        if weekMask == 0x7F { return "每天" }
        if weekMask == 0b0011111 { return "工作日" }
        if weekMask == 0b1100000 { return "周末" }
        let names = ["一", "二", "三", "四", "五", "六", "日"]
        let days = (0..<7).filter { weekMask >> UInt8($0) & 1 == 1 }
        return days.map { "周" + names[$0] }.joined(separator: "、")
    }

    /// 时间显示（07:05）
    var timeText: String {
        String(format: "%02d:%02d", hour, minute)
    }
}
