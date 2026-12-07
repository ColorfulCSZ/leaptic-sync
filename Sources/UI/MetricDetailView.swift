import Foundation
import SwiftUI
import Charts
import UIKit

// MARK: - 指标详情页（参考 Apple 健康 / 华为运动健康）
// 顶部粒度切换（日 / 周 / 月）→ 统计值（平均/最高/最低）→ 趋势图
// 日视图带日期切换；睡眠另有分期横条与分期时长；周/月按天聚合

enum MetricDetail: String, Hashable {
    case heartRate = "心率"
    case restingHR = "静息心率"
    case hrv = "HRV"
    case sleepHR = "睡眠心率"
    case sleep = "睡眠"
    case stress = "压力"
    case spo2 = "血氧"
    case temperature = "体温"

    var unit: String {
        switch self {
        case .heartRate, .restingHR, .sleepHR: return "bpm"
        case .hrv: return "ms"
        case .stress: return ""
        case .spo2: return "%"
        case .temperature: return "℃"
        case .sleep: return ""
        }
    }

    var color: Color {
        switch self {
        case .heartRate: return .red
        case .restingHR: return .pink
        case .hrv: return .purple
        case .sleepHR: return .pink
        case .sleep: return .blue
        case .stress: return .orange
        case .spo2: return .teal
        case .temperature: return .brown
        }
    }

    /// 详情页底部补充说明
    var footnote: String? { nil }
}

enum DetailRange: String, CaseIterable {
    case day = "日"
    case week = "周"
    case month = "月"

    var days: Int {
        switch self {
        case .day: return 1
        case .week: return 7
        case .month: return 30
        }
    }
}

struct MetricDetailView: View {
    @EnvironmentObject var engine: SyncEngine
    let metric: MetricDetail

    @State private var range: DetailRange = .day
    /// 0 = 今天（仅日视图使用，与协议补拉范围一致最多 29 天）
    @State private var dayOffset = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Picker("粒度", selection: $range) {
                    ForEach(DetailRange.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                if metric == .temperature {
                    Button {
                        copyTemperatureSamples()
                    } label: {
                        Label("复制体温样本", systemImage: "doc.on.doc")
                            .font(.caption)
                    }
                }

                if metric == .sleep {
                    sleepContent
                } else {
                    metricContent
                    if metric == .hrv, range == .day, let s = summary(for: dayOffset) {
                        nightHRVSection(s)
                    }
                }

                if let note = metric.footnote {
                    Text(note)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Text("数据来自戒指同步，本地最近 60 天；写入 Apple 健康与 Intervals.icu 的口径一致。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding()
        }
        .navigationTitle(metric.rawValue)
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 通用指标（心率 / 静息心率 / HRV / 压力 / 血氧 / 体温）

    @ViewBuilder
    private var metricContent: some View {
        switch range {
        case .day:
            dayNav
            if let s = summary(for: dayOffset) {
                let pts = dayPoints(s)
                if pts.isEmpty {
                    emptyState("当日暂无 \(metric.rawValue) 数据")
                } else {
                    statRow(dayStatItems(s, values: pts.map(\.value)))
                    dayChart(pts, s: s)
                }
            } else {
                emptyState("当日暂无数据，点\"立即同步\"从戒指拉取")
            }
        case .week, .month:
            Text(range == .week ? "近 7 天（按天均值）" : "近 30 天（按天均值）")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            let pts = aggregatePoints
            if pts.isEmpty {
                emptyState("暂无数据，点\"立即同步\"从戒指拉取")
            } else {
                statRow(statItems(for: pts.map(\.value)))
                aggregateChart(pts)
            }
        }
    }

    /// 日视图曲线；静息心率叠加全天心率 + 阈值线；点按/拖动显示时间与数值
    @ViewBuilder
    private func dayChart(_ pts: [ChartPoint], s: DaySummary) -> some View {
        if metric == .restingHR, let r = s.restingHR {
            ScrubChart(points: pts, color: .red, unit: "", rule: (Double(r), .pink))
        } else {
            ScrubChart(points: pts, color: metric.color, unit: metric.unit)
        }
    }

    @ViewBuilder
    private func aggregateChart(_ pts: [ChartPoint]) -> some View {
        if metric == .sleep {
            ScrubChart(points: pts, color: metric.color, unit: "", barStyle: true, dayView: false)
        } else {
            ScrubChart(points: pts, color: metric.color, unit: metric.unit, showPoints: true, dayView: false)
        }
    }

    private func copyTemperatureSamples() {
        let lines = engine.records.compactMap { s -> String? in
            let vals = s.temperature.map(\.value).filter { $0 > 0 }
            guard !vals.isEmpty else { return nil }
            let avg = vals.reduce(0, +) / Double(vals.count)
            return "\(s.wellnessDate)\t均值 \(String(format: "%.2f", avg))℃\t\(vals.count) 点\t\(String(format: "%.1f", vals.min()!))–\(String(format: "%.1f", vals.max()!))℃"
        }
        UIPasteboard.general.string = lines.isEmpty ? "暂无体温样本" : lines.joined(separator: "\n")
    }

    /// HRV 详情页：睡眠块内夜间巡测样本曲线（最终睡眠 HRV）
    @ViewBuilder
    private func nightHRVSection(_ s: DaySummary) -> some View {
        let samples = SyncEngine.sleepHRVSamples(
            forWellnessDate: s.wellnessDate, samples: engine.nightSamples, records: engine.records)
        let pts = samples.map {
            ChartPoint(id: Int($0.t.timeIntervalSince1970), date: $0.t, value: $0.v)
        }
        let vals = samples.map(\.v).sorted()
        let avg = vals.isEmpty ? 0.0 : vals.reduce(0, +) / Double(vals.count)
        let lo = vals.first ?? 0
        let hi = vals.last ?? 0

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("睡眠期 HRV 曲线").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(samples.count) 次").font(.caption).foregroundColor(.secondary)
            }
            if pts.isEmpty {
                Text("当夜没有落在睡眠块内的巡测样本")
                    .font(.caption).foregroundColor(.secondary)
            } else {
                statRow([
                    ("均值", String(format: "%.0f ms", avg)),
                    ("最低", String(format: "%.0f ms", lo)),
                    ("最高", String(format: "%.0f ms", hi)),
                ])
                ScrubChart(points: pts, color: .indigo, unit: "ms", showPoints: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
    }

    // MARK: - 睡眠

    @ViewBuilder
    private var sleepContent: some View {
        switch range {
        case .day:
            dayNav
            if let s = summary(for: dayOffset), !s.sleepBlocks.isEmpty {
                let m = s.sleepStageMinutes
                let start = s.sleepBlocks.map(\.start).min()
                let end = s.sleepBlocks.map(\.end).max()
                statRow([
                    ("总时长", HealthView.durationText(s.sleepingSeconds)),
                    ("入睡", start?.formatted(date: .omitted, time: .shortened) ?? "—"),
                    ("醒来", end?.formatted(date: .omitted, time: .shortened) ?? "—"),
                ])
                VStack(alignment: .leading, spacing: 10) {
                    Text("睡眠分期").font(.subheadline).foregroundColor(.secondary)
                    SleepStageBar(blocks: s.sleepBlocks)
                    Divider()
                    stageRow(.deep, "深睡", m.deep)
                    stageRow(.light, "浅睡", m.light)
                    stageRow(.rem, "REM", m.rem)
                    stageRow(.awake, "清醒", m.awake)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
            } else {
                emptyState("当夜无睡眠数据")
            }
        case .week, .month:
            Text(range == .week ? "近 7 天（每晚总时长）" : "近 30 天（每晚总时长）")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            let pts = aggregatePoints
            if pts.isEmpty {
                emptyState("暂无睡眠数据")
            } else {
                let hours = pts.map(\.value)
                statRow([
                    ("平均", HealthView.durationText(Int((hours.reduce(0, +) / Double(hours.count)) * 3600))),
                    ("最长", HealthView.durationText(Int((hours.max() ?? 0) * 3600))),
                    ("最短", HealthView.durationText(Int((hours.min() ?? 0) * 3600))),
                ])
                aggregateChart(pts)
            }
        }
    }

    private func stageRow(_ stage: SleepStage, _ label: String, _ minutes: Int) -> some View {
        HStack {
            Circle()
                .fill(stageColor(stage))
                .frame(width: 10, height: 10)
            Text(label)
            Spacer()
            Text(minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分" : "\(minutes) 分")
                .foregroundColor(.secondary)
        }
        .font(.subheadline)
    }

    private func stageColor(_ stage: SleepStage) -> Color {
        switch stage {
        case .deep: return .indigo
        case .light: return .blue
        case .rem: return .purple
        case .awake: return .orange
        case .unspecified: return .gray
        }
    }

    // MARK: - 公共组件

    private var dayNav: some View {
        HStack {
            Button {
                dayOffset += 1
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(dayOffset >= 29)

            Spacer()
            Text(dayTitle)
                .font(.headline)
            Spacer()

            Button {
                dayOffset -= 1
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(dayOffset <= 0)
        }
        .padding(.horizontal, 4)
    }

    private var dayTitle: String {
        let day = DeviceTime.localMidnight(dayOffset: dayOffset)
        if dayOffset == 0 { return "今天" }
        if dayOffset == 1 { return "昨天" }
        return day.formatted(date: .abbreviated, time: .omitted)
    }

    private func statRow(_ items: [(String, String)]) -> some View {
        HStack {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(spacing: 4) {
                    Text(item.1)
                        .font(.title3.bold())
                        .minimumScaleFactor(0.6)
                    Text(item.0)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
    }

    /// 平均 / 最高 / 最低
    private func statItems(for values: [Double]) -> [(String, String)] {
        let vals = values.filter { $0 > 0 || metric == .stress }
        guard !vals.isEmpty else { return [("平均", "—"), ("最高", "—"), ("最低", "—")] }
        let avg = vals.reduce(0, +) / Double(vals.count)
        return [
            ("平均", formatValue(avg)),
            ("最高", formatValue(vals.max() ?? 0)),
            ("最低", formatValue(vals.min() ?? 0)),
        ]
    }

    /// 日视图统计：静息心率特殊（静息值 + 全天均值 + 全天范围），其余为平均/最高/最低
    private func dayStatItems(_ s: DaySummary, values: [Double]) -> [(String, String)] {
        if metric == .restingHR {
            return [
                ("静息心率", s.restingHR.map { formatValue(Double($0)) } ?? "—"),
                ("全天均值", s.hrStats.map { formatValue($0.avg) } ?? "—"),
                ("全天范围", s.hrStats.map { "\($0.min)–\($0.max) bpm" } ?? "—"),
            ]
        }
        return statItems(for: values)
    }

    private func formatValue(_ v: Double) -> String {
        switch metric {
        case .heartRate, .restingHR, .sleepHR: return String(format: "%.0f bpm", v)
        case .hrv: return String(format: "%.0f ms", v)
        case .stress: return String(format: "%.0f", v)
        case .spo2: return String(format: "%.0f %%", v)
        case .temperature: return String(format: "%.2f ℃", v)
        case .sleep: return HealthView.durationText(Int(v * 3600))
        }
    }

    private func emptyState(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.line.downtrend.xyaxis")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }

    // MARK: - 数据源

    private func summary(for dayOffset: Int) -> DaySummary? {
        let day = DeviceTime.localMidnight(dayOffset: dayOffset)
        let key = DaySummary.dateFormatter.string(from: day)
        return engine.records.first { $0.wellnessDate == key }
    }

    /// 日视图序列点
    private func dayPoints(_ s: DaySummary) -> [ChartPoint] {
        switch metric {
        case .heartRate:
            guard let hr = s.heartRate else { return [] }
            return HealthView.hrPoints(hr, dayStart: s.dayStart)
        case .restingHR:
            // 叠加全天心率曲线（阈值线画静息值）
            guard let hr = s.heartRate else { return [] }
            return HealthView.hrPoints(hr, dayStart: s.dayStart)
        case .hrv:
            guard let hrv = s.hrv else { return [] }
            return HealthView.hrvPoints(hrv, dayStart: s.dayStart)
        case .sleepHR:
            return DaySummary.sleepingHRPoints(s)
        case .stress:
            return s.pressure.map {
                ChartPoint(id: $0.minute,
                           date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                           value: $0.value)
            }
        case .spo2:
            return s.spo2.map {
                ChartPoint(id: $0.minute,
                           date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                           value: $0.value)
            }
        case .temperature:
            return s.temperature.map {
                ChartPoint(id: $0.minute,
                           date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                           value: $0.value)
            }
        case .sleep:
            return []
        }
    }

    /// 周/月视图：按天聚合（心率/HRV/压力/血氧/体温取当天均值，静息心率取当日值，睡眠取小时数）
    private var aggregatePoints: [ChartPoint] {
        var out: [ChartPoint] = []
        for off in (0..<range.days).reversed() {
            guard let s = summary(for: off), let v = dailyValue(s) else { continue }
            out.append(ChartPoint(id: off, date: s.dayStart, value: v))
        }
        return out
    }

    private func dailyValue(_ s: DaySummary) -> Double? {
        switch metric {
        case .heartRate: return s.hrStats?.avg
        case .restingHR: return s.restingHR.map(Double.init)
        case .hrv: return s.avgHRV
        case .sleepHR: return s.avgSleepingHR
        case .stress: return s.pressureAvg
        case .spo2:
            let v = s.spo2.map(\.value).filter { $0 > 0 }
            return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
        case .temperature:
            let v = s.temperature.map(\.value).filter { $0 > 0 }
            return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
        case .sleep:
            return s.sleepingSeconds > 0 ? Double(s.sleepingSeconds) / 3600 : nil
        }
    }
}
