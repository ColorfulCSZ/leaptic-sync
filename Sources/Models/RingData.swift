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

/// 睡眠 15 分钟段原始数据（opcode 68 路径 A，对应 BleSleepDetails）
struct SleepSegmentData {
    /// 段号 0..95（当天 00:00 起每 15 分钟一段）
    var timeIndex: Int
    /// qualities[1]：1=入睡起点段 2=醒来终点段 3/4/5=中间段 6=补充段（语义见规格 §7 待验证）
    var kind: Int
    /// qualities[2]：该段内有效睡眠时长（分钟）
    var durationMin: Int
    /// qualities[3]：<=50 深睡、==128 清醒、其余浅睡（语义见规格 §7 待验证）
    var quality: Int
}

/// 睡眠分期（String 原始值，保证持久化解码稳定）
enum SleepStage: String, Codable {
    case deep
    case light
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
    /// 压力样本（opcode 20）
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

    /// 各分期时长（分钟）：深睡 / 浅睡 / 清醒
    var sleepStageMinutes: (deep: Int, light: Int, awake: Int) {
        var deep = 0.0, light = 0.0, awake = 0.0
        for b in sleepBlocks {
            switch b.stage {
            case .deep: deep += b.duration
            case .light: light += b.duration
            case .awake: awake += b.duration
            case .unspecified: light += b.duration
            }
        }
        return (Int((deep / 60).rounded()), Int((light / 60).rounded()), Int((awake / 60).rounded()))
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

    /// 静息心率（v1 近似：全天非零心率最小值，待 Phase 3 校准）
    var restingHR: Int? {
        guard let hr = heartRate else { return nil }
        let vals = hr.slots.filter { $0 > 0 }
        return vals.min()
    }

    /// 步数总数（优先取"今日步数"，否则明细求和）
    var stepTotal: Int? {
        if let steps = steps { return steps }
        guard let slots = stepSlots else { return nil }
        return slots.reduce(0, +)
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
