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
    /// 大数据串口服务（睡眠等，规格 §2.5）
    static let serialServiceUUID = CBUUID(string: "de5bf728-d711-4e47-af26-65e3012a5dc7")
    static let serialWriteUUID = CBUUID(string: "de5bf72a-d711-4e47-af26-65e3012a5dc7")
    static let serialNotifyUUID = CBUUID(string: "de5bf729-d711-4e47-af26-65e3012a5dc7")
    static let deviceInfoServiceUUID = CBUUID(string: "180A")
    static let firmwareRevisionUUID = CBUUID(string: "2A26")
    static let hardwareRevisionUUID = CBUUID(string: "2A27")

    /// 扫描发现的周边设备（供 UI 列表选择；戒指通常不在广播包携带服务 UUID，不能只按服务过滤）
    struct DiscoveredDevice: Identifiable, Equatable {
        let id: UUID
        var name: String
        var rssi: Int
    }

    @Published private(set) var state: LinkState = .idle
    @Published private(set) var discovered: [DiscoveredDevice] = []
    /// 设备信息（固件/硬件版本）
    @Published private(set) var firmware: String?
    @Published private(set) var hardware: String?

    /// 通知数据回调（由命令层接管）
    var onNotification: ((Data) -> Void)?
    /// 全量通知帧回调（设备推送监听用，与 onNotification 并行，互不影响）
    var onPushFrame: ((Data) -> Void)?
    /// 旁观帧回调（夜间巡测 tick 等用，与上面两路并行，互不影响）
    var onAuxFrame: ((Data) -> Void)?
    /// 大数据串口通知回调（由大数据层接管）
    var onSerialNotification: ((Data) -> Void)?
    /// 蓝牙状态变化回调
    var onStateChange: ((LinkState) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var serialWriteChar: CBCharacteristic?
    private var serialNotifyChar: CBCharacteristic?
    private var wantConnected = false
    /// 用户主动断开（暂停自动重连/自动刷新的恢复；start()/scan()/connect() 任一即清除）
    private(set) var userDisconnected = false
    private var restoreID = "icu.leaptic.ble.restore"
    /// 扫描到的外设缓存（按 UUID 索引，供 connect(to:) 使用）
    private var knownPeripherals: [UUID: CBPeripheral] = [:]
    private static let preferredNameKey = "ble.preferredDeviceName"
    /// 已配对外设的 CoreBluetooth 标识（首次连接成功后记住，之后免扫描直连）
    private static let preferredIDKey = "ble.preferredDeviceID"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: restoreID,
        ])
    }

    /// 开始工作：优先免扫描直连已配对设备（首次连接成功后会记住 CoreBluetooth 标识，
    /// iOS 对已知外设的 connect 请求在设备进入范围时自动完成），无配对记录才扫描。
    func start() {
        wantConnected = true
        userDisconnected = false
        guard central.state == .poweredOn else { return }
        if let p = peripheral {
            setState(.connecting)
            central.connect(p, options: nil)
            return
        }
        // 1. 直连已记住的设备（无需扫描，设备一进范围就连上）
        if let id = UserDefaults.standard.string(forKey: Self.preferredIDKey).flatMap(UUID.init(uuidString:)),
           let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            beginConnection(p)
            return
        }
        // 2. 系统级已连接的设备（戒指可能一直与手机保持连接）
        if let p = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID, Self.serialServiceUUID]).first {
            beginConnection(p)
            return
        }
        // 3. 兜底：全量扫描
        scan()
    }

    /// 全量扫描（不按服务 UUID 过滤——戒指广播包通常不带服务 UUID，按服务过滤会永远扫不到）。
    /// 发现的设备进 discovered 列表；名称匹配启发式或用户点选后连接。
    func scan() {
        guard central.state == .poweredOn else { return }
        // 手动扫描 = 放弃挂起的旧连接（换新戒指时用），否则挂起请求会一直占着"连接中"
        if let p = peripheral, state != .ready {
            central.cancelPeripheralConnection(p)
            peripheral = nil
        }
        discovered.removeAll()
        central.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false,
        ])
        setState(.scanning)
    }

    /// 手动连接列表中的某个设备
    func connect(to id: UUID) {
        guard let entry = knownPeripherals[id] else { return }
        userDisconnected = false
        central.stopScan()
        // 记住用户选择（CoreBluetooth 标识 + 名称），下次启动免扫描直连
        UserDefaults.standard.set(entry.identifier.uuidString, forKey: Self.preferredIDKey)
        UserDefaults.standard.set(entry.name, forKey: Self.preferredNameKey)
        beginConnection(entry)
    }

    private func beginConnection(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        setState(.connecting)
        central.connect(p, options: nil)
    }

    func disconnect() {
        wantConnected = false
        userDisconnected = true
        central.stopScan()
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        peripheral = nil
        writeChar = nil
        notifyChar = nil
        serialWriteChar = nil
        serialNotifyChar = nil
        setState(.idle)
    }

    /// 断线恢复：放弃旧外设引用后走 start() 的直连链。
    /// 不直接 scan()：iOS 后台禁止无服务 UUID 过滤的扫描，且本戒指广播不带服务 UUID，
    /// 夜间断线后扫描永远扫不到；start() 先按记住的 identifier / 已连接列表直连（后台可用）。
    func recover() {
        wantConnected = true
        if let p = peripheral, state != .ready {
            central.cancelPeripheralConnection(p)
            peripheral = nil
        }
        writeChar = nil
        notifyChar = nil
        serialWriteChar = nil
        serialNotifyChar = nil
        start()
    }

    /// 写请求帧到 6e400002（特征支持 Write 时用 withResponse，否则降级无响应写）
    func send(_ data: Data) {
        guard let p = peripheral, let c = writeChar else { return }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(data, for: c, type: type)
    }

    /// 写大数据帧到串口特征 de5bf72a
    func sendSerial(_ data: Data) {
        guard let p = peripheral, let c = serialWriteChar else { return }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(data, for: c, type: type)
    }

    /// 大数据串口通道就绪（旧固件可能没有该服务）
    var isSerialReady: Bool { serialWriteChar != nil && serialNotifyChar != nil }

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
        // 后台恢复：接管上次的外设并重新发现服务。
        // 进程被系统重启后特征缓存为空，若不重新 discoverServices，
        // writeChar/notifyChar 永远为 nil，isReady 永不成立（夜间巡测/自动同步全失效）。
        if let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = ps.first {
            peripheral = p
            p.delegate = self
            wantConnected = true
            // 已连接的外设 connect() 会立即回调 didConnect → discoverServices；
            // 未连接的外设则发起重连，两条路都会走到服务发现
            central.connect(p, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        knownPeripherals[peripheral.identifier] = peripheral
        let name = peripheral.name
            ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? "未知设备"
        let rssi = RSSI.intValue
        if let i = discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
            discovered[i].rssi = rssi
            discovered[i].name = name
        } else {
            discovered.append(DiscoveredDevice(id: peripheral.identifier, name: name, rssi: rssi))
        }
        discovered.sort { $0.rssi > $1.rssi }

        // 自动连接：上次配对的设备标识 / 设备名，或名称含 Leaptic/Oudmon/Ring 关键字，
        // 或广播带戒指数据服务 UUID（用户也可手动点选）
        guard self.peripheral == nil, state != .connecting, state != .ready else { return }
        let savedID = UserDefaults.standard.string(forKey: Self.preferredIDKey)
        let preferred = UserDefaults.standard.string(forKey: Self.preferredNameKey)
        let advUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let isCandidate = peripheral.identifier.uuidString == savedID
            || name == preferred
            || Self.nameLooksLikeRing(name)
            || advUUIDs.contains(Self.serviceUUID)
        if isCandidate {
            central.stopScan()
            UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.preferredIDKey)
            self.peripheral = peripheral
            peripheral.delegate = self
            setState(.connecting)
            central.connect(peripheral, options: nil)
        }
    }

    /// 名称启发式：匹配不到就靠 UI 设备列表手动选
    private static func nameLooksLikeRing(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("leaptic") || n.contains("oudmon") || n.contains("ring")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // 记住配对设备：之后启动/断线都免扫描直连
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.preferredIDKey)
        peripheral.discoverServices([Self.serviceUUID, Self.serialServiceUUID, Self.deviceInfoServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        self.peripheral = nil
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
        serialWriteChar = nil
        serialNotifyChar = nil
        // 主动放弃的连接（断开/重新扫描换设备）不触发重连
        guard self.peripheral === peripheral else {
            if !wantConnected { setState(.idle) }
            return
        }
        if wantConnected {
            setState(.connecting)
            // 断线自动重连：先按原外设直连（快）；10 秒未连上则回退全量扫描，
            // 防设备地址轮换后直连永远挂起（表现为"一直连接中"）
            central.connect(peripheral, options: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.wantConnected,
                      self.state != .ready, self.state != .idle else { return }
                self.recover()
            }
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
            } else if s.uuid == Self.serialServiceUUID {
                peripheral.discoverCharacteristics([Self.serialWriteUUID, Self.serialNotifyUUID], for: s)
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
            case Self.serialWriteUUID:
                serialWriteChar = c
            case Self.serialNotifyUUID:
                serialNotifyChar = c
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
            onPushFrame?(data)
            onAuxFrame?(data)
        case Self.serialNotifyUUID:
            onSerialNotification?(data)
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
