import Foundation

// MARK: - 本地设置与状态存储（UserDefaults）
struct LocalStore {
    enum Key: String {
        case apiKey = "intervals.apiKey"
        case athleteId = "intervals.athleteId"
        case backfillDays = "sync.backfillDays"
        case lastSyncDate = "sync.lastSyncDate"
    }

    private let defaults = UserDefaults.standard

    var apiKey: String {
        get { defaults.string(forKey: Key.apiKey.rawValue) ?? "" }
        set { defaults.set(newValue, forKey: Key.apiKey.rawValue) }
    }

    var athleteId: String {
        get { defaults.string(forKey: Key.athleteId.rawValue) ?? "0" }
        set { defaults.set(newValue, forKey: Key.athleteId.rawValue) }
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
}
