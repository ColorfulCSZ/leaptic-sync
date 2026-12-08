import Foundation

// MARK: - 大数据通道（规格 §2.5）
// 独立串口服务 de5bf728（写 de5bf72a / 通知 de5bf729），信封与分块重组对应
// LargeDataHandler.A / LargeDataParser；睡眠天块布局对应 LargeDataHandler.q0/o0。
// 真机验证：睡眠请求 action=39 payload=[daysBack, 1] → 同时回 39（正常睡眠）与 62（小睡）两股流。

enum LargeDataCodec {
    /// CRC16.calcCrc16 移植：init 0xFFFF，反射多项式 0xA001，无最终异或
    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1
            }
        }
        return crc
    }

    /// 信封（LargeDataHandler.A）：[0xBC][action][len16 LE][crc16(payload) LE][payload]
    static func encodeFrame(action: UInt8, payload: Data) -> Data {
        var frame = Data([0xBC, action])
        frame.append(contentsOf: le16(UInt16(payload.count)))
        frame.append(contentsOf: le16(crc16(payload)))
        frame.append(payload)
        return frame
    }

    /// 睡眠请求载荷（P0）：[daysBack, 1]
    static func sleepPayload(daysBack: Int) -> Data {
        Data([UInt8(clamping: daysBack), 0x01])
    }

    static func le16(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
    }
}

/// 大数据分块重组（LargeDataParser 移植）：
/// 以 0xBC 开头的块为起始块（记 expected = 帧[2..4] LE），后续块拼接，
/// 总长-6 == expected 时整帧完成；溢出复位。
struct LargeDataReassembler {
    private var buffer = Data()
    private var expected = 0
    private var assembling = false

    mutating func feed(_ chunk: Data) -> [Data] {
        var frames: [Data] = []
        var rest = chunk
        // 一次通知可能粘包多帧（体温一天一帧连发）；必须逐帧拆完，不能只取首帧。
        while !rest.isEmpty {
            if !assembling {
                guard rest.count >= 6, rest[rest.startIndex] == 0xBC else { break }
                expected = Int(rest[rest.index(rest.startIndex, offsetBy: 2)])
                    | (Int(rest[rest.index(rest.startIndex, offsetBy: 3)]) << 8)
                buffer = Data()
                let take = min(expected + 6, rest.count)
                buffer.append(rest.prefix(take))
                rest = Data(rest.dropFirst(take))
                if buffer.count - 6 >= expected {
                    frames.append(buffer)
                    reset()
                } else {
                    assembling = true
                }
            } else {
                let need = max(0, expected + 6 - buffer.count)
                let take = min(need, rest.count)
                guard take > 0 else { break }
                buffer.append(rest.prefix(take))
                rest = Data(rest.dropFirst(take))
                if buffer.count - 6 >= expected {
                    frames.append(buffer)
                    reset()
                }
            }
        }
        return frames
    }

    mutating func reset() {
        buffer = Data()
        expected = 0
        assembling = false
    }
}

// MARK: - 睡眠大数据天块（LargeDataHandler.q0/o0 共用布局）

struct SleepBigDay {
    /// 天偏移（0 = 当天，天块内 dayIndex）
    var dayIndex: Int
    /// 入睡/醒来：当日分钟数（醒来 <= 入睡 表示跨午夜）
    var startMin: Int
    var endMin: Int
    /// 分期对 [t, d]：t = 类型码（3=深睡 2=浅睡 4=REM 5=清醒 0/1=其他），d = 时长分钟
    var segments: [(type: Int, minutes: Int)]
}

enum SleepBigDataParser {
    /// 整帧（含 0xBC 信封）→ 天块列表。
    /// 天块：[dayIndex][dayLength=块长-2][入睡min LE16][醒来min LE16]([t][d])*
    static func parse(_ frame: Data) -> [SleepBigDay] {
        var days: [SleepBigDay] = []
        guard frame.count >= 8 else { return days }
        let b = [UInt8](frame)
        var pos = 7
        while pos + 2 <= b.count {
            let dayIndex = Int(b[pos])
            let dayLength = Int(b[pos + 1])
            let blockEnd = min(pos + dayLength + 2, b.count)
            let block = Array(b[pos..<blockEnd])
            guard block.count >= 6 else { break }
            let startMin = Int(block[2]) | (Int(block[3]) << 8)
            let endMin = Int(block[4]) | (Int(block[5]) << 8)
            var segments: [(type: Int, minutes: Int)] = []
            var i = 6
            while i + 1 < block.count {
                let t = Int(Int8(bitPattern: block[i]))
                segments.append((t, Int(block[i + 1])))
                i += 2
            }
            days.append(SleepBigDay(dayIndex: dayIndex, startMin: startMin, endMin: endMin, segments: segments))
            pos += dayLength + 2
        }
        return days
    }

    /// 设备分期类型码 → 睡眠分期（L6()/y0() 映射链 + 真机对照验证）
    static func stage(_ code: Int) -> SleepStage {
        switch code {
        case 3: return .deep
        case 2: return .light
        case 4: return .rem
        case 5: return .awake
        default: return .unspecified   // 0/1：官方 App 亦映射为占位
        }
    }
}

/// 串口帧收集器：喂通知分片，重组整帧；收齐 expectedActions 中的流或超时即完成。
/// 完成判定二选一：
/// - completeOnExpected = true（默认，睡眠用）：action 齐即完成（39+62 两股流）
/// - completeOnExpected = false（legacy 历史）：设备连发多帧（体温 4 天 = 4 帧），
///   用"首帧后静默 quietSeconds 无新块"判定完成，避免只拿到第一帧
final class SerialFrameCollector {
    private let expectedActions: Set<Int>
    private let completeOnExpected: Bool
    private let quietSeconds: Double?
    /// 额外完成条件：例如 action37 必须等到 dayIndex=0（当天）帧到达才能收尾，
    /// 否则设备最后才发的当天帧会被 2.5 秒静默判定漏掉。
    private let stopWhen: ((Data) -> Bool)?
    private let lock = NSLock()
    private var reasm = LargeDataReassembler()
    private var frames: [Data] = []
    private var continuation: CheckedContinuation<[Data], Never>?
    private var finished = false
    private var quietTask: Task<Void, Never>?

    init(expectedActions: Set<Int> = [39, 62],
         completeOnExpected: Bool = true,
         quietSeconds: Double? = nil,
         stopWhen: ((Data) -> Bool)? = nil) {
        self.expectedActions = expectedActions
        self.completeOnExpected = completeOnExpected
        self.quietSeconds = quietSeconds
        self.stopWhen = stopWhen
    }

    /// 由 BLE 串口通知回调调用
    func feed(_ chunk: Data) {
        lock.lock()
        let newFrames = reasm.feed(chunk)
        frames.append(contentsOf: newFrames)
        let actions = Set(frames.compactMap { frame -> Int? in
            guard frame.count > 1 else { return nil }
            return Int(frame[frame.index(frame.startIndex, offsetBy: 1)])
        })
        let complete = (completeOnExpected && actions.isSuperset(of: expectedActions))
            || newFrames.contains(where: { stopWhen?($0) == true })
        let snapshot = frames
        var cont: CheckedContinuation<[Data], Never>?
        if complete, !finished {
            finished = true
            cont = continuation
            continuation = nil
        }
        // 指定 stopWhen 的请求（action37）只认目标帧或整体超时，绝不被静默提前收尾：
        // 当天帧是最后到达的，静默窗口一旦短于帧间隔就会漏掉今天。
        if !finished, !snapshot.isEmpty, let quiet = quietSeconds, stopWhen == nil {
            quietTask?.cancel()
            quietTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(quiet * 1_000_000_000))
                self?.finish()
            }
        }
        lock.unlock()
        cont?.resume(returning: snapshot)
    }

    /// 等待完成（两股流齐）或超时，返回已收集的整帧
    func wait(timeout: TimeInterval) async -> [Data] {
        await withCheckedContinuation { cont in
            lock.lock()
            if finished {
                let snapshot = frames
                lock.unlock()
                cont.resume(returning: snapshot)
                return
            }
            continuation = cont
            lock.unlock()
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.finish()
            }
        }
    }

    private func finish() {
        lock.lock()
        var cont: CheckedContinuation<[Data], Never>?
        if !finished {
            finished = true
            cont = continuation
            continuation = nil
        }
        quietTask?.cancel()
        quietTask = nil
        let snapshot = frames
        lock.unlock()
        cont?.resume(returning: snapshot)
    }
}

// MARK: - 血氧/体温历史（legacy 事件格式，规格 §5.7 真机结论）
// action 42 血氧历史（LargeDataHandler.m0）：49 字节/天块，块[0]=dayIndex（几天前），
//   块[1..48] 奇偶两列各 24 值（真机实测两列相同），取奇数列 = 每小时一格（槽 i = i:00），值 = SpO2 %。
//   请求 payload=[daysBack]（真机实测设备忽略参数，回全部存量天块）。
// action 37 体温历史（LargeDataHandler.x0）：帧[6]=dayIndex 帧[7]=interval 分钟，
//   帧[8..] 每槽 1 字节，0=无数据，值=(b+200)/10 ℃；48 槽 = 30 分钟一格。
//   请求 payload=[daysBack]（真机实测设备忽略参数，可能连发多天）。
// 原生主路径是 action119（见 IntervalTemperatureParser），payload=[dayIndex, packetIndex]；
// 早期用 action119 + [0x03] 探测到 7B 空帧，是因为 payload 不符合原生分页格式。
enum LegacyHistoryParser {
    /// 42 血氧整帧 → [(dayIndex, 24 个小时槽值)]（取奇数列；0 = 无数据）
    static func parseBloodOxygen(_ frame: Data) -> [(dayIndex: Int, values: [Int])] {
        var out: [(dayIndex: Int, values: [Int])] = []
        let b = [UInt8](frame)
        guard b.count >= 6 else { return out }
        let total = Int(b[2]) | (Int(b[3]) << 8)
        let days = min(total / 49, (b.count - 6) / 49)
        for i in 0..<days {
            let block = Array(b[(6 + i * 49)..<(6 + (i + 1) * 49)])
            var values: [Int] = []
            var j = 1
            while j < block.count {
                values.append(Int(block[j]))
                j += 2
            }
            out.append((Int(block[0]), values))
        }
        return out
    }

    /// 37 体温整帧 → (dayIndex, interval 分钟, 槽值 ℃；0.0 = 无数据)
    static func parseTemperature(_ frame: Data) -> (dayIndex: Int, interval: Int, slots: [Double]) {
        let b = [UInt8](frame)
        guard b.count >= 8 else { return (0, 30, []) }
        let dayIndex = Int(b[6])
        let interval = max(1, Int(b[7]))
        let slots = b[8...].map { $0 == 0 ? 0.0 : (Double($0) + 200) / 10 }
        return (dayIndex, interval, slots)
    }

    /// action37 当天帧判定。真机按 dayIndex 3→2→1→0 连发，当天帧最后到达。
    static func isTemperatureDayZero(_ frame: Data) -> Bool {
        let b = [UInt8](frame)
        return b.count > 6 && b[1] == 37 && b[6] == 0
    }
}

/// action119 间隔体温（原生 App 主路径）：
/// 请求 payload=[dayIndex, packetIndex]；响应 [6]=dayIndex [7]=interval [8]=packetCount [9]=packetIndex，
/// [10..] 每 2 字节 LE 原始值 /100 = ℃；packetCount=0 表示该天无数据。
enum IntervalTemperatureParser {
    static func parse(_ frame: Data) -> (dayIndex: Int, interval: Int, packetCount: Int, packetIndex: Int, values: [Double])? {
        let b = [UInt8](frame)
        guard b.count >= 10, b[1] == 119 else { return nil }
        let dayIndex = Int(b[6])
        let interval = max(1, Int(b[7]))
        let packetCount = Int(b[8])
        let packetIndex = Int(b[9])
        var values: [Double] = []
        var i = 10
        while i + 1 < b.count {
            let raw = Int(b[i]) | (Int(b[i + 1]) << 8)
            values.append(Double(raw) / 100.0)
            i += 2
        }
        return (dayIndex, interval, packetCount, packetIndex, values)
    }
}
