import Foundation

// MARK: - 本地设置与状态存储（UserDefaults）
struct LocalStore {
    enum Key: String {
        case apiKey = "intervals.apiKey"
        case athleteId = "intervals.athleteId"
        case intervalsAutoSyncEnabled = "intervals.autoSyncEnabled"
        case backfillDays = "sync.backfillDays"
        case lastSyncDate = "sync.lastSyncDate"
        case lastFullSyncDate = "sync.lastFullSyncDate"
        case autoSyncMinutes = "sync.autoSyncMinutes"
        // 戒指监测开关（设置页写入，SyncEngine 下发设备）
        case hrMonitorEnabled = "device.hrMonitorEnabled"
        case hrIntervalMinutes = "device.hrIntervalMinutes"
        case hrvEnabled = "device.hrvEnabled"
        case spo2Enabled = "device.spo2Enabled"
        case pressureEnabled = "device.pressureEnabled"
        case temperatureEnabled = "device.temperatureEnabled"
        // 手机控制开关（DevicePushMonitor 读取，与 push.* 键同名）
        case cameraRemoteEnabled = "push.cameraRemoteEnabled"
        case findPhoneEnabled = "push.findPhoneEnabled"
        // 占位开关（下一批接入消息推送/闹钟）
        case notifyEnabled = "device.notifyEnabled"
        case alarmEnabled = "device.alarmEnabled"
        // 夜间 HRV 巡测（睡眠窗内定时跑 80 秒 type-10 测量会话）
        case nightPatrolEnabled = "hrv.nightPatrolEnabled"
        case nightPatrolFollowSleep = "hrv.nightPatrolFollowSleep"
        case nightStartMinutes = "hrv.nightStartMinutes"
        case nightEndMinutes = "hrv.nightEndMinutes"
        case nightPatrolInterval = "hrv.nightPatrolInterval"
        case nightPatrolPrecise = "hrv.nightPatrolPrecise"
        case nightHRVSamples = "hrv.nightSamples"
        case settingsMigration20261205 = "settings.migration20261205"
    }

    private let defaults = UserDefaults.standard

    /// 一次性迁移：老版本默认把心率间隔存成 5，升级后强制回到 1 分钟；
    /// 同时清掉完整同步节流，保证升级后首启一定拉一次体温/血氧历史。
    static func migrateIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Key.settingsMigration20261205.rawValue) else { return }
        let v = defaults.integer(forKey: Key.hrIntervalMinutes.rawValue)
        if v == 0 || v == 5 {
            defaults.set(1, forKey: Key.hrIntervalMinutes.rawValue)
        }
        defaults.removeObject(forKey: Key.lastFullSyncDate.rawValue)
        defaults.set(true, forKey: Key.settingsMigration20261205.rawValue)
    }

    var apiKey: String {
        get { defaults.string(forKey: Key.apiKey.rawValue) ?? "" }
        set { defaults.set(newValue, forKey: Key.apiKey.rawValue) }
    }

    var athleteId: String {
        get { defaults.string(forKey: Key.athleteId.rawValue) ?? "0" }
        set { defaults.set(newValue, forKey: Key.athleteId.rawValue) }
    }

    /// Intervals.icu 自动上传开关：关闭后同步仍会写本地和 Apple 健康，只跳过 Intervals 上传。
    var intervalsAutoSyncEnabled: Bool {
        get { boolValue(.intervalsAutoSyncEnabled, default: true) }
        set { defaults.set(newValue, forKey: Key.intervalsAutoSyncEnabled.rawValue) }
    }

    /// 补拉天数（默认 7 天，协议最多支持睡眠 30 天）
    var backfillDays: Int {
        get {
            let v = defaults.integer(forKey: Key.backfillDays.rawValue)
            return v > 0 ? min(v, 30) : 7
        }
        set { defaults.set(newValue, forKey: Key.backfillDays.rawValue) }
    }

    var lastSyncDate: Date? {
        get { defaults.object(forKey: Key.lastSyncDate.rawValue) as? Date }
        set { defaults.set(newValue, forKey: Key.lastSyncDate.rawValue) }
    }

    /// 上次完整同步时间（后台快拉不影响它；打开 App 的完整同步按此节流）
    var lastFullSyncDate: Date? {
        get { defaults.object(forKey: Key.lastFullSyncDate.rawValue) as? Date }
        set { defaults.set(newValue, forKey: Key.lastFullSyncDate.rawValue) }
    }

    /// 自动刷新间隔（分钟）：App 在前台时按该间隔自动拉取当日心率/HRV/步数/压力。0 = 关闭，默认 10
    var autoSyncMinutes: Int {
        get {
            guard defaults.object(forKey: Key.autoSyncMinutes.rawValue) != nil else { return 10 }
            return min(max(defaults.integer(forKey: Key.autoSyncMinutes.rawValue), 0), 60)
        }
        set { defaults.set(newValue, forKey: Key.autoSyncMinutes.rawValue) }
    }

    // MARK: 监测开关（未设置时取默认值）

    var hrMonitorEnabled: Bool {
        get { boolValue(.hrMonitorEnabled, default: true) }
        set { defaults.set(newValue, forKey: Key.hrMonitorEnabled.rawValue) }
    }

    /// 心率采集间隔（分钟，默认 1：睡眠期精度最高；1/5/10/30/60 可选）
    var hrIntervalMinutes: Int {
        get {
            let v = defaults.integer(forKey: Key.hrIntervalMinutes.rawValue)
            return v > 0 ? min(v, 255) : 1
        }
        set { defaults.set(newValue, forKey: Key.hrIntervalMinutes.rawValue) }
    }

    var hrvEnabled: Bool {
        get { boolValue(.hrvEnabled, default: true) }
        set { defaults.set(newValue, forKey: Key.hrvEnabled.rawValue) }
    }

    var spo2Enabled: Bool {
        get { boolValue(.spo2Enabled, default: true) }
        set { defaults.set(newValue, forKey: Key.spo2Enabled.rawValue) }
    }

    var pressureEnabled: Bool {
        get { boolValue(.pressureEnabled, default: true) }
        set { defaults.set(newValue, forKey: Key.pressureEnabled.rawValue) }
    }

    var temperatureEnabled: Bool {
        get { boolValue(.temperatureEnabled, default: true) }
        set { defaults.set(newValue, forKey: Key.temperatureEnabled.rawValue) }
    }

    // MARK: 夜间 HRV 巡测

    var nightPatrolEnabled: Bool {
        get { boolValue(.nightPatrolEnabled, default: false) }
        set { defaults.set(newValue, forKey: Key.nightPatrolEnabled.rawValue) }
    }

    /// 跟随睡眠监测窗口：用最近 7 天的真实入睡/醒来时间推断巡测窗口，默认开启。
    /// 关闭时回退到下面手写的就寝/起床时间。
    var nightPatrolFollowSleep: Bool {
        get { boolValue(.nightPatrolFollowSleep, default: true) }
        set { defaults.set(newValue, forKey: Key.nightPatrolFollowSleep.rawValue) }
    }

    /// 就寝时间（当日 0 点起分钟数，默认 23:00）
    var nightStartMinutes: Int {
        get {
            let v = defaults.integer(forKey: Key.nightStartMinutes.rawValue)
            return (0..<1440).contains(v) ? v : 23 * 60
        }
        set { defaults.set(newValue, forKey: Key.nightStartMinutes.rawValue) }
    }

    /// 起床时间（当日 0 点起分钟数，默认 07:00；可小于就寝 = 跨午夜窗口）
    var nightEndMinutes: Int {
        get {
            let v = defaults.integer(forKey: Key.nightEndMinutes.rawValue)
            return (0..<1440).contains(v) ? v : 7 * 60
        }
        set { defaults.set(newValue, forKey: Key.nightEndMinutes.rawValue) }
    }

    /// 巡测间隔（分钟）：15/30/60，默认 30
    var nightPatrolInterval: Int {
        get {
            let v = defaults.integer(forKey: Key.nightPatrolInterval.rawValue)
            return [15, 30, 60].contains(v) ? v : 30
        }
        set { defaults.set(newValue, forKey: Key.nightPatrolInterval.rawValue) }
    }

    /// 高精度模式：夜间会话从 80 秒延长到 5 分钟（HRV 分析标准短时窗，Task Force 1996），
    /// 稳定段从 30 秒提高到 120 秒。单点质量更高，代价是测量占空比增大。
    var nightPatrolPrecise: Bool {
        get { boolValue(.nightPatrolPrecise, default: false) }
        set { defaults.set(newValue, forKey: Key.nightPatrolPrecise.rawValue) }
    }

    /// 是否处于巡测时间窗（支持跨午夜，如 23:00–07:00）
    func isNightWindow(now: Date = Date()) -> Bool {
        let m = Calendar.current.dateComponents([.hour, .minute], from: now)
        let cur = (m.hour ?? 0) * 60 + (m.minute ?? 0)
        let s = nightStartMinutes, e = nightEndMinutes
        return s <= e ? (cur >= s && cur < e) : (cur >= s || cur < e)
    }

    // MARK: 夜间巡测样本（JSON 持久化，保留最近 7 天）

    struct NightHRVPoint: Codable {
        let t: Date
        let v: Double
        let frames: Int
    }

    var nightHRVSamples: [NightHRVPoint] {
        get {
            guard let data = defaults.data(forKey: Key.nightHRVSamples.rawValue),
                  let list = try? JSONDecoder().decode([NightHRVPoint].self, from: data) else { return [] }
            return list
        }
        set {
            let cutoff = Date().addingTimeInterval(-7 * 86400)
            let trimmed = newValue.filter { $0.t >= cutoff }
            if let data = try? JSONEncoder().encode(trimmed) {
                defaults.set(data, forKey: Key.nightHRVSamples.rawValue)
            }
        }
    }

    private func boolValue(_ key: Key, default def: Bool) -> Bool {
        guard defaults.object(forKey: key.rawValue) != nil else { return def }
        return defaults.bool(forKey: key.rawValue)
    }
}

// MARK: - 逐日记录持久化（JSON 文件）
// 合并规则：按本地日期覆盖，新数据空字段保留旧值；只保留最近 60 天。
struct RecordStore {
    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("day_records.json")
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    func load() -> [DaySummary] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? Self.decoder.decode([DaySummary].self, from: data) else { return [] }
        return list
    }

    /// 合并写入并返回全量（按日期倒序，最多 60 天）
    func upsert(_ summaries: [DaySummary]) -> [DaySummary] {
        var all = load()
        for s in summaries {
            let date = s.wellnessDate
            if let i = all.firstIndex(where: { $0.wellnessDate == date }) {
                all[i] = Self.merge(old: all[i], new: s)
            } else {
                all.append(s)
            }
        }
        all.sort { $0.dayStart > $1.dayStart }
        if all.count > 60 {
            all = Array(all.prefix(60))
        }
        if let data = try? Self.encoder.encode(all) {
            try? data.write(to: fileURL, options: .atomic)
        }
        return all
    }

    /// 新数据非空字段覆盖旧值，空字段保留旧值（多次同步互补）
    static func merge(old: DaySummary, new: DaySummary) -> DaySummary {
        var m = new
        if m.heartRate == nil { m.heartRate = old.heartRate }
        if m.hrv == nil { m.hrv = old.hrv }
        if m.sleepBlocks.isEmpty { m.sleepBlocks = old.sleepBlocks }
        if m.steps == nil { m.steps = old.steps }
        if m.stepSlots?.isEmpty != false { m.stepSlots = old.stepSlots }
        if m.spo2.isEmpty { m.spo2 = old.spo2 }
        if m.pressure.isEmpty { m.pressure = old.pressure }
        if m.temperature.isEmpty { m.temperature = old.temperature }
        if m.battery == nil { m.battery = old.battery }
        return m
    }
}
