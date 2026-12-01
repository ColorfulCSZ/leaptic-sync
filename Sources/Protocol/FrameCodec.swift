import Foundation

// MARK: - 设备时间换算
// 戒指内部使用"本地纪元"秒（把本地墙钟当 UTC 算出的秒数），换算规则见规格 §4：
//   真实 UTC 秒 = 设备秒 − 时区偏移
//   设备用秒   = 真实 UTC 秒 + 时区偏移
enum DeviceTime {
    /// 设备"本地纪元"秒 → 真实 UTC 秒
    static func utcSeconds(fromDevice seconds: Int) -> Int {
        seconds - tzOffset(atRawSeconds: seconds)
    }

    /// 真实 UTC 秒 → 设备"本地纪元"秒
    static func deviceSeconds(fromUTC seconds: Int) -> Int {
        seconds + tzOffset(atRawSeconds: seconds)
    }

    /// 时区偏移（秒）。与安卓实现一致：按原始秒数当 epoch 查询偏移
    static func tzOffset(atRawSeconds s: Int) -> Int {
        TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(s)))
    }

    /// dayOffset 对应的本地 0 点（0 = 今天，1 = 昨天……）
    static func localMidnight(dayOffset: Int) -> Date {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        return cal.date(byAdding: .day, value: -dayOffset, to: today) ?? today
    }

    /// 心率请求用："该日 00:00 的设备用秒"
    static func dayStartDeviceSeconds(dayOffset: Int) -> Int {
        deviceSeconds(fromUTC: Int(localMidnight(dayOffset: dayOffset).timeIntervalSince1970))
    }
}

// MARK: - 请求帧编码（规格 §2.1）
enum RingOpcode: UInt8 {
    case setTime = 1            // 校时
    case battery = 3            // 电量
    case setPhoneOS = 4         // 设置手机 OS
    case bindSuccess = 16       // 绑定成功（真机验证需要时才发）
    case heartRateHistory = 21  // 读心率历史
    case realTimeHeartRate = 30 // 实时心率
    case hrvEnable = 56         // HRV 开关
    case hrv = 57               // 读 HRV
    case functionSupport = 60   // 功能支持查询
    case sleepDetails = 68      // 读睡眠（15 分钟段）
    case dataDistribution = 70  // 数据分布查询
    case startHeartRate = 105   // 开始心率测量
    case stopHeartRate = 106    // 停止心率测量
    case userID = 124           // 用户 ID（真机验证需要时才发）
}

enum FrameCodec {
    /// 请求帧：固定 16 字节 [opcode][payload(14 字节，不足补 0)][sum8]
    static func encodeRequest(opcode: RingOpcode, payload: [UInt8] = []) -> Data {
        var frame = [UInt8](repeating: 0, count: 16)
        frame[0] = opcode.rawValue
        for (i, b) in payload.prefix(14).enumerated() {
            frame[1 + i] = b
        }
        // 校验 = 前 15 字节逐字节求和低 8 位
        let sum = frame[0..<15].reduce(0) { ($0 + Int($1)) & 0xFF }
        frame[15] = UInt8(sum)
        return Data(frame)
    }

    // MARK: 各命令请求载荷

    /// 校时（opcode 1）：BCD yy,mm,dd,HH,mm,ss + 语言（0=简体中文）
    static func setTimePayload(now: Date = Date()) -> [UInt8] {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        func bcd(_ v: Int) -> UInt8 { UInt8(((v / 10) << 4) | (v % 10)) }
        return [
            bcd((c.year ?? 2026) % 200), bcd(c.month ?? 1), bcd(c.day ?? 1),
            bcd(c.hour ?? 0), bcd(c.minute ?? 0), bcd(c.second ?? 0),
            0,
        ]
    }

    /// 心率历史（opcode 21）：4 字节小端"该日 00:00 设备用秒"
    static func heartRatePayload(dayOffset: Int) -> [UInt8] {
        le32(UInt32(bitPattern: Int32(DeviceTime.dayStartDeviceSeconds(dayOffset: dayOffset))))
    }

    /// HRV（opcode 57）：1 字节 dayOffset
    static func hrvPayload(dayOffset: Int) -> [UInt8] {
        [UInt8(clamping: dayOffset)]
    }

    /// 睡眠（opcode 68）：[dayOffset, 0x0F, segStart, segEnd]，0..95 共 96 段
    static func sleepPayload(dayOffset: Int) -> [UInt8] {
        [UInt8(clamping: dayOffset), 0x0F, 0, 95]
    }

    // MARK: 字节工具

    static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    static func u32LE(_ b: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(b[offset]) | (UInt32(b[offset + 1]) << 8) | (UInt32(b[offset + 2]) << 16) | (UInt32(b[offset + 3]) << 24)
    }

    static func u32BE(_ b: [UInt8], _ offset: Int) -> UInt32 {
        (UInt32(b[offset]) << 24) | (UInt32(b[offset + 1]) << 16) | (UInt32(b[offset + 2]) << 8) | UInt32(b[offset + 3])
    }

    /// BCD → 十进制整数（如 0x26 → 26）
    static func bcd(_ v: UInt8) -> Int {
        Int(v >> 4) * 10 + Int(v & 0x0F)
    }
}
