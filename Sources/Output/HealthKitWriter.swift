import Foundation
import HealthKit

// MARK: - HealthKit 写入
// 写入心率（BPM 点样本）、HRV SDNN（毫秒）、睡眠分析（分期块）。
// 幂等策略：写入前先删除当日本 App 数据源已有的同类样本，重复同步不产生重复记录。
final class HealthKitWriter {
    struct HealthKitError: Error, LocalizedError {
        var errorDescription: String?
    }

    private let store = HKHealthStore()

    private var heartRateType: HKQuantityType { HKQuantityType(.heartRate) }
    private var hrvType: HKQuantityType { HKQuantityType(.heartRateVariabilitySDNN) }
    private var sleepType: HKCategoryType { HKCategoryType(.sleepAnalysis) }

    /// 请求写入授权
    func requestAuthorization() async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitError(errorDescription: "此设备不支持 Apple 健康")
        }
        let share: Set<HKSampleType> = [heartRateType, hrvType, sleepType]
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            store.requestAuthorization(toShare: share, read: []) { success, error in
                if let error = error {
                    cont.resume(throwing: error)
                } else if success {
                    cont.resume()
                } else {
                    cont.resume(throwing: HealthKitError(errorDescription: "Apple 健康授权被拒绝"))
                }
            }
        }
    }

    /// 写入单日数据（心率 + HRV + 睡眠）
    func write(summary: DaySummary) async throws {
        let dayStart = summary.dayStart
        let dayEnd = dayStart.addingTimeInterval(86400)
        var samples: [HKSample] = []

        // 心率：5 分钟栅格 → 点样本
        if let hr = summary.heartRate {
            for (i, bpm) in hr.slots.enumerated() where bpm > 0 {
                let t = dayStart.addingTimeInterval(TimeInterval(i * hr.intervalMinutes * 60))
                let q = HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: Double(bpm))
                samples.append(HKQuantitySample(type: heartRateType, quantity: q, start: t, end: t))
            }
        }

        // HRV SDNN：毫秒
        if let hrv = summary.hrv {
            for (i, v) in hrv.slots.enumerated() where v > 0 {
                let t = dayStart.addingTimeInterval(TimeInterval(i * 5 * 60))
                let q = HKQuantity(unit: .secondUnit(with: .milli), doubleValue: Double(v))
                samples.append(HKQuantitySample(type: hrvType, quantity: q, start: t, end: t))
            }
        }

        // 睡眠分期块
        for b in summary.sleepBlocks where b.duration >= 60 {
            let value: HKCategoryValueSleepAnalysis
            switch b.stage {
            case .deep: value = .asleepDeep
            case .light: value = .asleepCore
            case .awake: value = .awake
            case .unspecified: value = .asleepUnspecified
            }
            samples.append(HKCategorySample(type: sleepType, value: value.rawValue, start: b.start, end: b.end))
        }

        guard !samples.isEmpty else { return }

        // 幂等：先清掉当日本 App 已写入的同类样本
        try await deleteExisting(from: dayStart, to: dayEnd)
        try await save(samples)
    }

    // MARK: 私有

    private func deleteExisting(from: Date, to: Date) async throws {
        for type in [heartRateType as HKSampleType, hrvType, sleepType] {
            let samples: [HKSample] = try await withCheckedThrowingContinuation { cont in
                let predicate = HKQuery.predicateForSamples(withStart: from, end: to, options: .strictStartDate)
                let sourcePredicate = HKQuery.predicateForObjects(from: HKSource.default())
                let compound = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate, sourcePredicate])
                let query = HKSampleQuery(sampleType: type, predicate: compound, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, results, error in
                    if let error = error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume(returning: results ?? [])
                    }
                }
                store.execute(query)
            }
            if !samples.isEmpty {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    store.delete(samples) { success, error in
                        if let error = error {
                            cont.resume(throwing: error)
                        } else if success {
                            cont.resume()
                        } else {
                            cont.resume(throwing: HealthKitError(errorDescription: "删除旧样本失败"))
                        }
                    }
                }
            }
        }
    }

    private func save(_ samples: [HKSample]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            store.save(samples) { success, error in
                if let error = error {
                    cont.resume(throwing: error)
                } else if success {
                    cont.resume()
                } else {
                    cont.resume(throwing: HealthKitError(errorDescription: "写入 Apple 健康失败"))
                }
            }
        }
    }
}
