import Foundation

// MARK: - 命令队列（串行执行 + 超时重试）
// 语义参考安卓 BleOperateManager：同一时间只有一条命令在途，超时后重发，最多重试 2 次。
// 同步编排层（SyncEngine）逐条 await 命令，天然保证串行。
final class CommandClient {
    enum CommandError: Error, LocalizedError {
        case notConnected
        case timeout
        case deviceError(UInt8)

        var errorDescription: String? {
            switch self {
            case .notConnected: return "戒指未连接"
            case .timeout: return "命令响应超时"
            case .deviceError(let code): return "设备返回错误（\(String(format: "0x%02X", code))）"
            }
        }
    }

    private let ble: BLESession
    private let maxRetry = 2

    init(ble: BLESession) {
        self.ble = ble
    }

    /// 执行一条命令：编码请求 → 写入 → 收集通知喂给解析器 → 完成/超时
    /// - Parameters:
    ///   - timeout: 整体超时（秒）；多包数据命令给足时间
    ///   - optionalResponse: true 时超时不算失败（如校时可能无应答）
    func execute<P: ResponseParser>(
        _ opcode: RingOpcode,
        payload: [UInt8] = [],
        timeout: TimeInterval,
        optionalResponse: Bool = false,
        makeParser: () -> P
    ) async throws -> P {
        var lastError: Error = CommandError.timeout
        for _ in 0...maxRetry {
            guard ble.isReady else {
                if optionalResponse { return makeParser() }
                lastError = CommandError.notConnected
                continue
            }
            do {
                return try await attempt(opcode, payload: payload, timeout: timeout, makeParser: makeParser)
            } catch CommandError.timeout {
                lastError = CommandError.timeout
                if optionalResponse { return makeParser() }
            } catch {
                // 设备错误位（opcode|0x80）不重试，直接抛出
                throw error
            }
        }
        throw lastError
    }

    /// 直写一帧（无应答命令，如消息推送 opcode 114 / NO_ACK）。
    /// 只写不监听，不占用 onNotification；调用方需保证与在途命令不并发（上层用 commandBusy 串行）。
    func sendNoAck(_ opcode: RingOpcode, payload: [UInt8]) throws {
        guard ble.isReady else { throw CommandError.notConnected }
        ble.send(FrameCodec.encodeRequest(opcode: opcode, payload: payload))
    }

    private func attempt<P: ResponseParser>(
        _ opcode: RingOpcode,
        payload: [UInt8],
        timeout: TimeInterval,
        makeParser: () -> P
    ) async throws -> P {
        let box = ParserBox(makeParser())
        let gate = ResumeGate()

        return try await withCheckedThrowingContinuation { continuation in
            // 通知数据 → 帧壳剥离 → 按 opcode 过滤 → 喂解析器；解析完成则结束本次命令。
            // 每条通知是 16 字节帧：[0]=opcode|错误位 [1..14]=14 字节载荷 [15]=校验和
            // （真机实测 + QCDataParser.parserAndDispatchNotifyData：copyOfRange(bArr, 1, len-1) 剥壳）
            ble.onNotification = { [weak self] data in
                guard let self = self else { return }
                guard data.count == 16 else { return } // 非标准帧，丢弃
                let bytes = [UInt8](data)
                let rawOpcode = bytes[0]
                // 设备推送（0x2F/0x72/0x73 等）与上一条命令的迟到应答：opcode 不匹配，丢弃
                guard (rawOpcode & 0x7F) == opcode.rawValue else { return }
                // 错误应答：opcode 位置 0x80 错误位，错误码在载荷首字节
                if rawOpcode & 0x80 != 0 {
                    gate.runOnce {
                        self.ble.onNotification = nil
                        continuation.resume(throwing: CommandError.deviceError(bytes[1]))
                    }
                    return
                }
                if box.parser.feed(Data(bytes[1...14])) {
                    gate.runOnce {
                        self.ble.onNotification = nil
                        continuation.resume(returning: box.parser)
                    }
                }
            }

            // 超时兜底
            let ns = UInt64(timeout * 1_000_000_000)
            Task {
                try? await Task.sleep(nanoseconds: ns)
                gate.runOnce { [weak self] in
                    self?.ble.onNotification = nil
                    continuation.resume(throwing: CommandError.timeout)
                }
            }

            // 发请求帧
            ble.send(FrameCodec.encodeRequest(opcode: opcode, payload: payload))
        }
    }
}

// MARK: - 工具：可变解析器装箱 / 一次性完成闸门
private final class ParserBox<P: ResponseParser> {
    var parser: P
    init(_ parser: P) { self.parser = parser }
}

/// 线程安全的一次性执行（通知回调、超时 Task 可能并发触发）
private final class ResumeGate {
    private let lock = NSLock()
    private var done = false

    func runOnce(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        body()
    }
}
