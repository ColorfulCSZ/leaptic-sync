import Foundation
import AVFoundation

// MARK: - 设备推送监听（戒指 → 手机事件）
// 帧格式 16B [opcode|0x80err][14B 载荷][sum8]；设备主动推送帧 opcode 位不带 0x80。
// opcode 已从 jadx BeanFactory 源码级确认：
//   2  = CameraNotifyRsp（payload[0]: 1=进入相机UI 2=拍照 3=结束；请求 CameraReq 同 opcode，[4]=武装 [5]=常亮 [6]=结束）
//   34 = FindPhoneRsp（找手机事件）
//   115 = DeviceNotifyRsp（0x73 触控手势原始事件通道）
@MainActor
final class DevicePushMonitor: ObservableObject {
    static let shared = DevicePushMonitor()

    struct PushEvent: Identifiable {
        let id = UUID()
        let date: Date
        let opcode: Int      // frame[0] & 0x7F
        let isResponse: Bool // frame[0] & 0x80 != 0（命令应答）
        let payloadHex: String
        let isValid: Bool    // 16 字节帧 + 校验和通过
    }

    @Published private(set) var events: [PushEvent] = []
    /// 找手机事件触发（ContentView 全屏弹窗 + 响铃）
    @Published var findPhoneAlertActive = false

    /// 相机触发回调（CameraView 挂接）
    var onCameraTrigger: (() -> Void)?

    /// 触发 opcode（BeanFactory 源码确认值；仍保留 UserDefaults 便于特殊固件覆盖）
    static var cameraOpcode: Int {
        get { UserDefaults.standard.object(forKey: "push.cameraOpcode") as? Int ?? 2 }
        set { UserDefaults.standard.set(newValue, forKey: "push.cameraOpcode") }
    }
    static var findPhoneOpcode: Int {
        get { UserDefaults.standard.object(forKey: "push.findPhoneOpcode") as? Int ?? 34 }
        set { UserDefaults.standard.set(newValue, forKey: "push.findPhoneOpcode") }
    }

    /// 相机遥控总开关（对齐原厂"智能触控"；关 = 不武装、不分发）
    static var cameraRemoteEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "push.cameraRemoteEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "push.cameraRemoteEnabled") }
    }
    /// 找手机提醒开关
    static var findPhoneEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "push.findPhoneEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "push.findPhoneEnabled") }
    }

    private var attached = false

    func attach(_ ble: BLESession) {
        guard !attached else { return }
        attached = true
        ble.onPushFrame = { [weak self] data in
            Task { @MainActor in self?.handle(data) }
        }
    }

    private func handle(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return }
        let opcode = Int(bytes[0] & 0x7F)
        let isResponse = bytes[0] & 0x80 != 0
        let payload = Array(bytes.dropFirst().dropLast())
        let hex = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        var valid = false
        if bytes.count >= 16 {
            let sum = bytes.prefix(15).reduce(0, &+)
            valid = (sum & 0xFF) == bytes[15]
        }
        let event = PushEvent(date: Date(), opcode: opcode,
                              isResponse: isResponse, payloadHex: hex, isValid: valid)
        events.insert(event, at: 0)
        if events.count > 60 { events.removeLast(events.count - 60) }

        // 设备主动推送（非应答帧）→ 功能分发
        guard !isResponse else { return }
        if opcode == Self.cameraOpcode {
            // CameraNotifyRsp payload[0]：1=进入相机UI 2=拍照 3=结束；只有 2 触发快门
            guard Self.cameraRemoteEnabled, bytes.count >= 2, bytes[1] == 2 else { return }
            onCameraTrigger?()
        } else if opcode == Self.findPhoneOpcode {
            guard Self.findPhoneEnabled else { return }
            findPhoneAlertActive = true
            FindPhoneSound.shared.play()
        }
    }

    func stopFindPhoneAlert() {
        findPhoneAlertActive = false
        FindPhoneSound.shared.stop()
    }
}

// MARK: - 找手机响铃（运行时合成警笛音，无需内置音频资源）
final class FindPhoneSound {
    static let shared = FindPhoneSound()

    private var player: AVAudioPlayer?
    private var url: URL?

    private func ensureToneFile() -> URL? {
        if let url { return url }
        // 合成 2 秒警笛（800↔1100Hz 交替），16-bit PCM WAV
        let sampleRate = 22050.0
        let seconds = 2.0
        let n = Int(sampleRate * seconds)
        var samples = [Int16](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            // 2 秒内频率在 800/1100Hz 之间按 2Hz 摆动
            let freq = 950.0 + 150.0 * sin(2 * .pi * 1.0 * t)
            let envelope = min(1.0, Double(i) / (sampleRate * 0.05)) // 50ms 淡入
            samples[i] = Int16(max(-1, min(1, 0.6 * envelope * sin(2 * .pi * freq * t))) * 32000)
        }
        var data = Data()
        func append(_ s: String) { data.append(s.data(using: .ascii)!) }
        func append32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func append16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        let dataSize = UInt32(n * 2)
        append("RIFF"); append32(36 + dataSize)
        append("WAVE"); append("fmt ")
        append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate) * 2)
        append16(2); append16(16)
        append("data"); append32(dataSize)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }

        let u = FileManager.default.temporaryDirectory.appendingPathComponent("findphone.wav")
        try? data.write(to: u)
        url = u
        return u
    }

    func play() {
        guard let u = ensureToneFile() else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.duckOthers])
        try? session.setActive(true)
        if player == nil { player = try? AVAudioPlayer(contentsOf: u) }
        player?.numberOfLoops = -1
        player?.volume = 1.0
        player?.play()
    }

    func stop() {
        player?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
