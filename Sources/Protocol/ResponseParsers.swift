import Foundation

// MARK: - 响应解析状态机
// 通知帧（戒指 → App）的分片语义见规格 §2.2：
//   [0] == 0x00       头包（[1]=总包数、[2]=间隔）
//   [0] == 0x01       首数据包（常带时间戳前置字段）
//   [0] == 0x02..N-1  后续数据包
//   [0] == 0xFF       终止符 / 无数据应答
// 电量、数据分布等单包响应直接用原始字节，无分片头。

/// 响应解析器：喂入一条通知数据，返回 true 表示本次响应完成
protocol ResponseParser {
    mutating func feed(_ packet: Data) -> Bool
}

// MARK: - 心率历史（opcode 21，对应 ReadHeartRateRsp）
struct HeartRateParser: ResponseParser {
    struct Parsed {
        /// 起始时刻（真实 UTC 秒）
        var startUTC: Int
        var intervalMinutes: Int
        /// 288 槽，0 = 无数据
        var slots: [Int]
    }

    private let dayOffset: Int
    private var expectedPackets = 0
    private var interval = 5
    private var buffer: [UInt8] = []
    private var writeIndex = 0        // 起始槽位偏移，之后按连续样本递增
    private var startUTC = 0
    private var finished = false

    /// 按起始槽偏移连续存放后的 288 槽结果
    private(set) var result = Parsed(startUTC: 0, intervalMinutes: 5, slots: [Int](repeating: 0, count: 288))

    init(dayOffset: Int) {
        self.dayOffset = dayOffset
    }

    mutating func feed(_ packet: Data) -> Bool {
        guard !finished else { return true }
        let b = Array(packet)
        guard !b.isEmpty else { return false }
        let idx = Int(b[0])

        if idx == 0xFF {
            // 终止符：解析结束
            finish()
            return true
        }

        switch idx {
        case 0:
            // 头包：[1]=总包数，[2]=间隔（分钟）
            expectedPackets = Int(b[1])
            interval = max(1, Int(b[2]))
            if expectedPackets == 0 {
                // 当日无数据
                finish()
                return true
            }
            buffer = [UInt8](repeating: 0, count: expectedPackets * 13)
        case 1:
            // 首数据包：[1..4]=当日起始"本地纪元秒"（小端）→ 真实 UTC 秒
            guard b.count >= 5 else { return false }
            let deviceSec = Int32(bitPattern: FrameCodec.u32LE(b, 1))
            startUTC = DeviceTime.utcSeconds(fromDevice: Int(deviceSec))
            // 起始槽位 = 起始时间的当日分钟数 / interval
            let c = Calendar.current.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: TimeInterval(startUTC)))
            writeIndex = ((c.hour ?? 0) * 60 + (c.minute ?? 0)) / interval
            appendSamples(Array(b.dropFirst(5)))
        default:
            appendSamples(Array(b.dropFirst()))
            if idx == expectedPackets - 1 {
                finish()
                return true
            }
        }
        return false
    }

    private mutating func appendSamples(_ samples: [UInt8]) {
        // 与原版 ReadHeartRateRsp.f() 一致：缓冲区按需扩容（起始槽位 + 新样本），不得丢样本
        for s in samples {
            if writeIndex >= buffer.count {
                buffer.append(contentsOf: [UInt8](repeating: 0, count: max(13, writeIndex + 1 - buffer.count)))
            }
            buffer[writeIndex] = s
            writeIndex += 1
        }
    }

    private mutating func finish() {
        finished = true
        var slots = [Int](repeating: 0, count: 288)
        // 与原版 i() 一致：缓冲区索引即槽位（当日第 n 个 interval 样本），直接拷贝。
        // 不做 interval/5 折算——UI 与 HealthKit 均按 索引 × interval 计算时刻。
        for (n, v) in buffer.enumerated() {
            if n >= 288 { break }
            slots[n] = Int(v)
        }
        // 今天：截断到当前时刻（防设备返回未来脏数据）
        if dayOffset == 0 {
            let now = Calendar.current.dateComponents([.hour, .minute], from: Date())
            let cutoff = (((now.hour ?? 0) * 60 + (now.minute ?? 0)) / interval) + 1
            if cutoff < slots.count {
                for i in cutoff..<slots.count where slots[i] != 0 {
                    slots[i] = 0
                }
            }
        }
        result = Parsed(startUTC: startUTC, intervalMinutes: interval, slots: slots)
    }
}

// MARK: - HRV（opcode 57，对应 HRVRsp）
struct HRVParser: ResponseParser {
    struct Parsed {
        /// 设备回报的天偏移
        var dayIndex: Int
        /// 288 槽，单位毫秒，0 = 无数据
        var slots: [Int]
    }

    private var expectedPackets = 0
    private var range = 30          // g：间隔字段，槽距 = max(1, range/5)
    private var startInterval = 0   // h：起始间隔
    private var slots = [Int](repeating: 0, count: 288)
    private var writeIndex = 0
    private var dayIndex = -1
    private var finished = false
    /// 双字节配对模式（首样本包探测一次，见 HRVRsp.l）
    private var pairedMode: Bool? = nil
    /// 配对模式下跨包进位的半对
    private var pendingLo: Int? = nil

    private(set) var result = Parsed(dayIndex: -1, slots: [Int](repeating: 0, count: 288))

    mutating func feed(_ packet: Data) -> Bool {
        guard !finished else { return true }
        let b = Array(packet)
        guard !b.isEmpty else { return false }
        let idx = Int(b[0])

        if idx == 0xFF {
            finish()
            return true
        }

        switch idx {
        case 0:
            expectedPackets = Int(b[1])
            if b.count > 3 {
                startInterval = Int(Int8(bitPattern: b[3]))
                range = startInterval == 0 ? 60 : Int(b[2])
            } else {
                startInterval = 0
                range = Int(b[2])
            }
            if expectedPackets == 0 {
                finish()
                return true
            }
        case 1:
            dayIndex = Int(Int8(bitPattern: b[1]))
            appendSamples(Array(b.dropFirst(2)))
        default:
            appendSamples(Array(b.dropFirst()))
            if idx == expectedPackets - 1 {
                finish()
                return true
            }
        }
        return false
    }

    /// 样本编码（对应 HRVRsp.m）：两字节合成，特殊情形直接取单字节
    private func combine(_ lo: Int, _ hi: Int) -> Int {
        let v = (hi << 8) | lo
        if hi == 0 { return lo }
        if lo == 0 { return hi }
        return v <= 255 ? v : 0
    }

    private mutating func appendSamples(_ bytes: [UInt8]) {
        if pairedMode == nil {
            pairedMode = Self.detectPaired(bytes)
        }
        let stride = max(1, range / 5)
        func put(_ value: Int) {
            let slot = writeIndex * stride
            if slot < slots.count {
                slots[slot] = value
                writeIndex += 1
            }
        }
        if pairedMode == true {
            var i = 0
            if let lo = pendingLo, !bytes.isEmpty {
                put(combine(lo, Int(bytes[0])))
                pendingLo = nil
                i = 1
            }
            while i < bytes.count {
                if i + 1 < bytes.count {
                    put(combine(Int(bytes[i]), Int(bytes[i + 1])))
                    i += 2
                } else {
                    pendingLo = Int(bytes[i])
                    i += 1
                }
            }
        } else {
            for v in bytes {
                put(Int(v))
            }
        }
    }

    /// 配对探测（对应 HRVRsp.l）：若含零字节的字节对数量 >= 对数-1，按双字节配对解析
    private static func detectPaired(_ bytes: [UInt8]) -> Bool {
        let pairs = bytes.count / 2
        guard pairs > 0 else { return false }
        var zeroPairs = 0
        var i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 0 || bytes[i + 1] == 0 {
                zeroPairs += 1
            }
            i += 2
        }
        return zeroPairs >= pairs - 1
    }

    private mutating func finish() {
        finished = true
        result = Parsed(dayIndex: dayIndex, slots: slots)
    }
}

// MARK: - 数据分布（opcode 70，对应 QueryDataDistributionRsp）
// 单包原始响应：前 4 字节大端位图（哪些天有数据）
struct DistributionParser: ResponseParser {
    private(set) var bitmap: UInt32 = 0
    private var finished = false

    /// 分布查询失败时的兜底：假定每天都有数据（无数据的天返回空包，代价很小）
    static func allData() -> DistributionParser {
        var p = DistributionParser()
        p.bitmap = .max
        return p
    }

    mutating func feed(_ packet: Data) -> Bool {
        guard !finished else { return true }
        let b = Array(packet)
        guard b.count >= 4 else {
            // 短帧（异常响应）：与超时同策略按"每天都有数据"兜底。
            // 按 bitmap=0 处理会把非 0 日全部跳过补拉，静默丢数据
            bitmap = .max
            finished = true
            return true
        }
        bitmap = FrameCodec.u32BE(b, 0)
        finished = true
        return true
    }

    /// bit0 = dayOffset 0（bit 顺序待真机验证，见规格 §7-3）
    func hasData(dayOffset: Int) -> Bool {
        guard dayOffset >= 0, dayOffset < 32 else { return false }
        return bitmap & (UInt32(1) << dayOffset) != 0
    }
}

// MARK: - 电量（opcode 3，对应 BatteryRsp）
// 单包原始响应：[0]=电量百分比，[1]==1 表示充电中
struct BatteryParser: ResponseParser {
    private(set) var level = 0
    private(set) var charging = false
    private var finished = false

    mutating func feed(_ packet: Data) -> Bool {
        guard !finished else { return true }
        let b = Array(packet)
        guard !b.isEmpty else {
            finished = true
            return true
        }
        level = min(max(Int(b[0]), 0), 100)
        charging = b.count > 1 && b[1] == 1
        finished = true
        return true
    }
}

// MARK: - 功能支持（opcode 60，对应 DeviceSupportFunctionRsp）
// 单包响应；CommandClient 已剥掉 opcode，payload[0] = Java bArr[1]。
// supportIntervalTemperature = Java bArr[7] & 0x80 → payload[6] & 0x80。
struct FunctionSupportParser: ResponseParser {
    private(set) var supportsIntervalTemperature = false
    private(set) var supportsSkinTemperature = false
    private(set) var raw: [UInt8] = []

    mutating func feed(_ packet: Data) -> Bool {
        let b = Array(packet)
        raw = b
        if b.count >= 7 {
            supportsIntervalTemperature = (b[6] & 0x80) != 0
        }
        if b.count >= 3 {
            supportsSkinTemperature = (b[2] & 0x01) != 0
        }
        return true
    }
}

// MARK: - 闹钟（opcode 36，对应 ReadAlarmRsp）
// 单包响应：[0]=索引 [1]=开关 [2]=时(BCD) [3]=分(BCD) [4..10]=7 个星期开关字节
// weekMask bit i = [4+i]（AlarmEntity.enableTheWeek 索引；bit0=周一待真机核对）
struct AlarmParser: ResponseParser {
    private(set) var result: RingAlarm?
    private var finished = false

    mutating func feed(_ packet: Data) -> Bool {
        guard !finished else { return true }
        finished = true
        let b = Array(packet)
        guard b.count >= 11 else { return true }
        var mask: UInt8 = 0
        for i in 0..<7 where b[4 + i] != 0 {
            mask |= UInt8(1 << i)
        }
        result = RingAlarm(
            index: Int(b[0]),
            enabled: b[1] != 0,
            hour: FrameCodec.bcd(b[2]),
            minute: FrameCodec.bcd(b[3]),
            weekMask: mask
        )
        return true
    }
}

// MARK: - 通用 ACK（校时等命令的简单应答）
struct AckParser: ResponseParser {
    private var finished = false

    mutating func feed(_ packet: Data) -> Bool {
        if !finished {
            finished = true
            return true
        }
        return true
    }
}

// MARK: - 压力序列（opcode 55，对应 PressureReq/PressureRsp）
// 真机验证：戒指压力走本命令（opcode 20 是手环通道，戒指不应答）。
// 载荷分片：
//   [0]==0x00 头包：[1]=count 总包数，[2]=interval 分钟；count==0 → 无数据
//   [0]==0x01 首数据包：[1]=dayOffset，[2..]=槽值（12 个）
//   [0]==n    后续包：[1..]=槽值（13 个）；n == count-1 完成
//   [0]==0xFF 终止符
// 槽值 0 = 无数据；槽 n 时刻 = 当日 0 点 + n × interval 分钟
struct PressureSeriesParser: ResponseParser {
    struct Parsed {
        var dayOffset: Int
        var intervalMin: Int
        var slots: [Int]
    }

    private var count = 0
    private var interval = 30
    private var buffer: [Int] = []
    private var dayOffset = -1
    private var finished = false

    private(set) var result = Parsed(dayOffset: -1, intervalMin: 30, slots: [])

    mutating func feed(_ packet: Data) -> Bool {
        guard !finished else { return true }
        let b = Array(packet)
        guard !b.isEmpty else {
            finish()
            return true
        }
        let idx = Int(b[0])

        if idx == 0xFF {
            finish()
            return true
        }
        switch idx {
        case 0:
            count = Int(b[1])
            interval = (b.count > 2 && b[2] != 0) ? Int(b[2]) : 30
            if count == 0 {
                finish()
                return true
            }
        case 1:
            dayOffset = Int(Int8(bitPattern: b[1]))
            buffer.append(contentsOf: b.dropFirst(2).map(Int.init))
        default:
            buffer.append(contentsOf: b.dropFirst().map(Int.init))
            if idx == count - 1 {
                finish()
                return true
            }
        }
        return false
    }

    private mutating func finish() {
        finished = true
        result = Parsed(dayOffset: dayOffset, intervalMin: interval, slots: buffer)
    }
}

// MARK: - 今日步数（opcode 72，对应 TodaySportDataRsp）
// 单包响应、无分片头。字段按大端解析（BLEDataFormatUtils.bytes2Int 为大端，jadx 未反转数组）：
//   [0..2] 总步数  [3..5] 跑步步数  [6..8] 卡路里  [9..11] 步行距离  [12..13] 运动时长(分钟，大端 16 位)
// 注意：协议里其它多字节整数都是小端；若真机数值离谱（如几百万步），改按小端解析。
struct StepsTodayParser: ResponseParser {
    struct Parsed {
        var totalSteps: Int
        var runningSteps: Int
        var calorie: Int
        var walkDistance: Int
        var sportDurationMin: Int
    }

    private(set) var result: Parsed?
    private var finished = false

    mutating func feed(_ packet: Data) -> Bool {
        guard !finished else { return true }
        finished = true
        let b = Array(packet)
        guard b.count >= 14 else { return true }
        result = Parsed(
            totalSteps: Self.u24BE(b, 0),
            runningSteps: Self.u24BE(b, 3),
            calorie: Self.u24BE(b, 6),
            walkDistance: Self.u24BE(b, 9),
            sportDurationMin: Self.u16BE(b, 12)
        )
        return true
    }

    private static func u24BE(_ b: [UInt8], _ o: Int) -> Int {
        (Int(b[o]) << 16) | (Int(b[o + 1]) << 8) | Int(b[o + 2])
    }

    private static func u16BE(_ b: [UInt8], _ o: Int) -> Int {
        (Int(b[o]) << 8) | Int(b[o + 1])
    }
}

// MARK: - 步数明细（opcode 67，对应 ReadDetailSportDataRsp）
// 首包 [0]&0xFF == 0xF0 → 初始化（[2]==1 表示卡路里 ×10 标志）；== 0xFF → 无数据
// 数据包：[0] BCD 年(+2000)  [1] BCD 月  [2] BCD 日  [3] 段号(0..95)  [4] 分片序号  [5] 总包数
//        [6..11]：calorie=LE16([6],[7])、steps=LE16([8],[9])、distance=LE16([10],[11])
// 结束：[4] == [5]-1
struct StepsDetailParser: ResponseParser {
    struct Segment {
        /// 段号 0..95（15 分钟段）
        var timeIndex: Int
        var steps: Int
        /// 卡路里（已按标志 ×10 还原，与官方算法一致；单位语义待真机对照）
        var calorie: Int
        /// 距离（米）
        var distanceMeters: Int
    }

    private(set) var segments: [Segment] = []
    private var packetIndex = 0
    private var calorieX10 = false
    private var finished = false

    mutating func feed(_ packet: Data) -> Bool {
        guard !finished else { return true }
        let b = Array(packet)
        guard !b.isEmpty else {
            finished = true
            return true
        }
        let tag = Int(b[0])

        if packetIndex == 0 {
            if tag == 0xFF {
                finished = true
                return true
            }
            if tag == 0xF0 {
                calorieX10 = b.count > 2 && Int(b[2]) == 1
                packetIndex += 1
                return false
            }
        } else if tag == 0xFF {
            // 中途终止符
            finished = true
            return true
        }

        guard b.count >= 12 else {
            finished = true
            return true
        }
        let cal = Int(b[6]) | (Int(b[7]) << 8)
        segments.append(Segment(
            timeIndex: Int(Int8(bitPattern: b[3])),
            steps: Int(b[8]) | (Int(b[9]) << 8),
            calorie: calorieX10 ? cal * 10 : cal,
            distanceMeters: Int(b[10]) | (Int(b[11]) << 8)
        ))
        packetIndex += 1
        if Int(b[4]) == Int(b[5]) - 1 {
            finished = true
            return true
        }
        return false
    }
}
