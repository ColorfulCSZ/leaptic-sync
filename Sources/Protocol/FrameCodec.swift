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
    case camera = 2             // 相机遥控（CameraReq；[4]=进入相机UI [5]=保持常亮 [6]=结束；推送 payload 2=拍照）
    case setTime = 1            // 校时
    case battery = 3            // 电量
    case setPhoneOS = 4         // 设置手机 OS
    case bindSuccess = 16       // 绑定成功（真机验证需要时才发）
    case setAlarm = 35          // 写闹钟
    case readAlarm = 36         // 读闹钟（按索引）
    case heartRateHistory = 21  // 读心率历史
    case heartRateSetting = 22  // 心率监测开关/间隔（MixtureReq）
    case realTimeHeartRate = 30 // 实时心率
    case findDevice = 80        // 找设备（让戒指震动，payload 55 AA）
    case spo2Setting = 44       // 血氧监测开关（MixtureReq）
    case stepsDetail = 67       // 某日步数明细（15 分钟段）
    case dataDistribution = 70  // 数据分布查询
    case stepsToday = 72        // 今日步数
    case pressureSetting = 54   // 压力监测开关（MixtureReq）
    case pressureSeries = 55    // 读压力序列（PressureReq，官方 App 戒指压力通道）
    case hrvEnable = 56         // HRV 开关（MixtureReq）
    case hrv = 57               // 读 HRV
    case sugarLipidsSetting = 58 // 血糖/体温/情绪等设置（MixtureReq，体温子命令 3）
    case functionSupport = 60   // 功能支持查询
    case startHeartRate = 105   // 开始心率测量
    case stopHeartRate = 106    // 停止心率测量
    case userID = 124           // 用户 ID（真机验证需要时才发）
    case pushMessage = 114      // 消息推送（PushMsgUintReq，NO_ACK）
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

    // MARK: 手动 HRV 测量会话（opcode 105/106，type 10；规格 §5.8）
    // 对应官方 StartHeartRateReq.getSimpleReq(TYPE_HRV=10) / StopHeartRateReq.stopHrv(当前值)：
    // 开始 = [10, 0]；停止 = [10, 会话最后 HRV 值, 0]（官方在 80 秒超时后发）

    static func startHRVMeasurePayload() -> [UInt8] {
        [10, 0]
    }

    static func stopHRVMeasurePayload(lastValue: Int) -> [UInt8] {
        [10, UInt8(clamping: lastValue), 0]
    }

    /// type-10 流帧解析（★ 2026-12-05 真机验证，probe_hrv_session.py）：
    /// [10][状态][HRV lo][HRV hi][?][RR lo][RR hi]…，帧率约 0.5s/帧
    /// - HRV：小端双字节；会话前段为 0，戒指算完（实测 ~54s）才报一次最终值
    /// - RR：小端双字节毫秒，逐帧更新（波动即逐搏变异）→ 60000/RR = 实时 BPM
    static func parseHRVMeasureFrame(_ payload: [UInt8]) -> (value: Int, rrMillis: Int, status: UInt8)? {
        guard payload.count >= 7, payload[0] == 10 else { return nil }
        let value = Int(payload[2]) | (Int(payload[3]) << 8)
        let rr = Int(payload[5]) | (Int(payload[6]) << 8)
        return (value, rr, payload[1])
    }

    // MARK: 手动体温测量（opcode 105/106，type 11）
    // 原生 StartHeartRateReq.getSimpleReq(TYPE_BODY_TEMPERATURE=11)：
    // 第二字节 = decimalToBCD(25) = 0x25（原生固定值；30s 兜底由调用方控制）；
    // 结束发 stopTemperatureCheck()=[11,0,0]。
    // 结果帧 payload = [11][状态][原始偏移]…，状态=0 时体温℃ = (payload[2] + 200) / 10。
    static func startManualTemperaturePayload() -> [UInt8] {
        [11, 0x25]
    }

    static func stopManualTemperaturePayload() -> [UInt8] {
        [11, 0, 0]
    }

    static func parseManualTemperatureFrame(_ payload: [UInt8]) -> (status: UInt8, temperature: Double?)? {
        guard payload.count >= 3, payload[0] == 11 else { return nil }
        let status = payload[1]
        guard status == 0 else { return (status, nil) }
        let raw = Int(payload[2])
        guard raw > 0 else { return (status, nil) }
        let tenths = raw + 200
        guard (201...455).contains(tenths) else { return (status, nil) }
        return (status, Double(tenths) / 10.0)
    }

    // MARK: 监测设置（均为 MixtureReq：[子命令][参数…]，ACK 应答）

    /// 心率监测设置（opcode 22，HeartRateSettingReq）：
    /// 读 [01]；写 [02, 开(1)/关(2), 间隔分钟]
    static func heartRateSettingPayload(enabled: Bool, intervalMinutes: Int) -> [UInt8] {
        [0x02, enabled ? 0x01 : 0x02, UInt8(clamping: intervalMinutes)]
    }

    /// HRV 开关（opcode 56，HrvSettingReq）：读 [01]；写 [02, 1/0]
    static func hrvSettingPayload(enabled: Bool) -> [UInt8] {
        [0x02, enabled ? 0x01 : 0x00]
    }

    /// 血氧监测设置（opcode 44，BloodOxygenSettingReq）：读 [01]；写 [02, 1/0]
    static func spo2SettingPayload(enabled: Bool) -> [UInt8] {
        [0x02, enabled ? 0x01 : 0x00]
    }

    /// 压力监测设置（opcode 54，PressureSettingReq）：读 [01]；写 [02, 1/0]
    /// （原 App 写时带缓存的间隔字节 [02, 1/0, i2, i3]，缺省间隔交给设备默认值）
    static func pressureSettingPayload(enabled: Bool) -> [UInt8] {
        [0x02, enabled ? 0x01 : 0x00]
    }

    /// 体温监测设置（opcode 58，SugarLipidsSettingReq 子命令 TYPE_TEMPERATURE=3）：
    /// 读 [03, 01]；写 [03, 02, 1/0, interval]（与官方 getWriteTemperatureInstance 一致，interval = 开 ? 1 : 0）
    static func temperatureSettingPayload(enabled: Bool) -> [UInt8] {
        [0x03, 0x02, enabled ? 0x01 : 0x00, enabled ? 0x01 : 0x00]
    }

    // MARK: 步数 / 压力序列

    /// 压力序列（opcode 55，PressureReq）：1 字节 dayOffset
    static func pressureSeriesPayload(dayOffset: Int) -> [UInt8] {
        [UInt8(clamping: dayOffset)]
    }

    /// 步数明细（opcode 67，ReadDetailSportDataReq）：[dayOffset, 15, segStart, segEnd, 1]
    static func stepsDetailPayload(dayOffset: Int) -> [UInt8] {
        [UInt8(clamping: dayOffset), 15, 0, 95, 1]
    }

    /// 找设备（opcode 80，FindDeviceReq）：payload 固定 [0x55, 0xAA]
    static func findDevicePayload() -> [UInt8] {
        [0x55, 0xAA]
    }

    // MARK: 消息推送（opcode 114，jadx PushMsgUintReq）

    /// 消息类型（PushMsgUintReq TYPE_* 常量）
    enum PushMsgType: UInt8, CaseIterable, Identifiable {
        case call = 0        // 来电（文本用号码数字）
        case sms = 1         // 短信
        case qq = 2
        case wechat = 3
        case phoneAction = 4 // 电话动作（接听/挂断）
        case facebook = 5
        case whatsapp = 6
        case twitter = 7
        case skype = 8
        case line = 9

        var id: UInt8 { rawValue }

        var displayName: String {
            switch self {
            case .call: return "来电"
            case .sms: return "短信"
            case .qq: return "QQ"
            case .wechat: return "微信"
            case .phoneAction: return "电话动作"
            case .facebook: return "Facebook"
            case .whatsapp: return "WhatsApp"
            case .twitter: return "Twitter"
            case .skype: return "Skype"
            case .line: return "Line"
            }
        }
    }

    /// 单包推送载荷：[类型, 包序号(1 起), 总包数, 文本分块 ≤11 字节]
    static func pushMessagePayload(type: PushMsgType, packetIndex: Int,
                                   totalPackets: Int, chunk: [UInt8]) -> [UInt8] {
        [type.rawValue, UInt8(clamping: packetIndex), UInt8(clamping: totalPackets)] + chunk
    }

    /// 文本 → 分包序列（UTF-8，每包 ≤11 字节，对应 jadx p()/q() 分包规则）
    /// 文本上限 66 字节（6 包）；空文本按类型给缺省值（来电数字 / "Msg"）
    static func pushMessagePackets(type: PushMsgType, text: String) -> [[UInt8]] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var utf8: [UInt8]
        if trimmed.isEmpty {
            utf8 = Array((type == .call ? "10000" : "Msg").utf8)
        } else {
            utf8 = Array(trimmed.utf8)
            if utf8.count > 66 { utf8 = Array(utf8.prefix(66)) }
        }
        let chunkSize = 11
        var chunks: [[UInt8]] = []
        var i = 0
        while i < utf8.count {
            chunks.append(Array(utf8[i..<min(i + chunkSize, utf8.count)]))
            i += chunkSize
        }
        if chunks.isEmpty { chunks.append([UInt8("Msg".utf8.first!)]) }
        return chunks
    }

    // MARK: 闹钟

    /// 读闹钟（opcode 36，ReadAlarmReq）：1 字节闹钟索引
    static func readAlarmPayload(index: Int) -> [UInt8] {
        [UInt8(clamping: index)]
    }

    /// 写闹钟（opcode 35，SetAlarmReq）：与 ReadAlarmRsp 同构
    /// [索引, 开关, 时(BCD), 分(BCD), 7×星期开关(0/1，bit0=周一)]
    static func setAlarmPayload(_ alarm: RingAlarm) -> [UInt8] {
        var p: [UInt8] = [
            UInt8(clamping: alarm.index),
            alarm.enabled ? 1 : 0,
            toBCD(alarm.hour),
            toBCD(alarm.minute),
        ]
        for i in 0..<7 {
            p.append((alarm.weekMask >> UInt8(i)) & 1 == 1 ? 1 : 0)
        }
        return p
    }

    // MARK: 字节工具

    /// 十进制 → BCD（如 26 → 0x26）
    static func toBCD(_ v: Int) -> UInt8 {
        UInt8(((v / 10) << 4) | (v % 10))
    }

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
