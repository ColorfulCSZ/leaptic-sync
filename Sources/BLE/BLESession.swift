import Foundation
import CoreBluetooth

// MARK: - BLE 会话层
// 职责：扫描/连接戒指（服务 6e40fff0）、订阅通知特征 6e400003、写入 6e400002、
// 断线自动重连、后台恢复（restore identifier）。协议编解码不在本层。
final class BLESession: NSObject, ObservableObject {
    enum LinkState: Equatable {
        case idle
        case scanning
        case connecting
        case ready
        case failed(String)

        var description: String {
            switch self {
            case .idle: return "未连接"
            case .scanning: return "扫描中…"
            case .connecting: return "连接中…"
            case .ready: return "已连接"
            case .failed(let m): return "异常：\(m)"
            }
        }
    }

    static let serviceUUID = CBUUID(string: "6e40fff0-b5a3-f393-e0a9-e50e24dcca9e")
    static let writeUUID = CBUUID(string: "6e400002-b5a3-f393-e0a9-e50e24dcca9e")
    static let notifyUUID = CBUUID(string: "6e400003-b5a3-f393-e0a9-e50e24dcca9e")
    static let deviceInfoServiceUUID = CBUUID(string: "180A")
    static let firmwareRevisionUUID = CBUUID(string: "2A26")
    static let hardwareRevisionUUID = CBUUID(string: "2A27")

    @Published private(set) var state: LinkState = .idle
    /// 设备信息（固件/硬件版本）
    @Published private(set) var firmware: String?
    @Published private(set) var hardware: String?

    /// 通知数据回调（由命令层接管）
    var onNotification: ((Data) -> Void)?
    /// 蓝牙状态变化回调
    var onStateChange: ((LinkState) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var wantConnected = false
    private var restoreID = "icu.leaptic.ble.restore"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: restoreID,
        ])
    }

    /// 开始工作：蓝牙就绪后扫描（或重连系统恢复的外设）
    func start() {
        wantConnected = true
        if central.state == .poweredOn {
            if peripheral == nil {
                scan()
            } else {
                central.connect(peripheral!, options: nil)
                setState(.connecting)
            }
        }
    }

    func scan() {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: [Self.serviceUUID], options: nil)
        setState(.scanning)
    }

    func disconnect() {
        wantConnected = false
        central.stopScan()
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        peripheral = nil
        writeChar = nil
        notifyChar = nil
        setState(.idle)
    }

    /// 写请求帧到 6e400002（特征支持 Write 时用 withResponse，否则降级无响应写）
    func send(_ data: Data) {
        guard let p = peripheral, let c = writeChar else { return }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(data, for: c, type: type)
    }

    var isReady: Bool { state == .ready }

    private func setState(_ s: LinkState) {
        guard state != s else { return }
        state = s
        onStateChange?(s)
    }
}

// MARK: - CBCentralManagerDelegate
extension BLESession: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if wantConnected {
                start()
            }
        case .poweredOff:
            setState(.failed("蓝牙已关闭"))
        case .unauthorized:
            setState(.failed("无蓝牙权限"))
        case .unsupported:
            setState(.failed("设备不支持 BLE"))
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // 后台恢复：接管上次的外设
        if let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = ps.first {
            peripheral = p
            p.delegate = self
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        setState(.connecting)
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID, Self.deviceInfoServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        setState(.failed("连接失败：\(error?.localizedDescription ?? "未知")"))
        if wantConnected {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.scan()
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        writeChar = nil
        notifyChar = nil
        if wantConnected {
            setState(.connecting)
            // 断线自动重连
            central.connect(peripheral, options: nil)
        } else {
            setState(.idle)
        }
    }
}

// MARK: - CBPeripheralDelegate
extension BLESession: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for s in services {
            if s.uuid == Self.serviceUUID {
                peripheral.discoverCharacteristics([Self.writeUUID, Self.notifyUUID], for: s)
            } else if s.uuid == Self.deviceInfoServiceUUID {
                peripheral.discoverCharacteristics([Self.firmwareRevisionUUID, Self.hardwareRevisionUUID], for: s)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for c in chars {
            switch c.uuid {
            case Self.writeUUID:
                writeChar = c
            case Self.notifyUUID:
                notifyChar = c
                // 使能通知（写 CCCD 0x2902）
                peripheral.setNotifyValue(true, for: c)
            case Self.firmwareRevisionUUID:
                peripheral.readValue(for: c)
            case Self.hardwareRevisionUUID:
                peripheral.readValue(for: c)
            default:
                break
            }
        }
        // 写特征就绪 + 通知使能完成后视为可用
        if writeChar != nil && notifyChar != nil {
            setState(.ready)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == Self.notifyUUID, characteristic.isNotifying,
           writeChar != nil, notifyChar != nil {
            setState(.ready)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        switch characteristic.uuid {
        case Self.notifyUUID:
            onNotification?(data)
        case Self.firmwareRevisionUUID:
            firmware = String(data: data, encoding: .utf8)
        case Self.hardwareRevisionUUID:
            hardware = String(data: data, encoding: .utf8)
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        // 写失败仅记录；命令层靠超时重试兜底
        if let error = error {
            NSLog("BLE 写失败: %@", error.localizedDescription)
        }
    }
}
