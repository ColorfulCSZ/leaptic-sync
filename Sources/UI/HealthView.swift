import Foundation
import SwiftUI
import Charts

// MARK: - 健康页（参考 Apple 健康「摘要」）
// 精简头部（日期导航 + 状态胶囊 + 同步按钮）→ 概览卡片网格（两列）→ 近 7 天横滑趋势
// 卡片点进详情页（日/周/月）；图表用 Swift Charts
struct HealthView: View {
    @EnvironmentObject var engine: SyncEngine

    /// 0 = 今天，1 = 昨天……（协议按 dayOffset 补拉，最多 29 天）
    @State private var dayOffset = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    header

                    if let s = summary(for: dayOffset) {
                        overview(s)
                    } else {
                        emptyDay
                    }

                    trendSection
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("健康")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        NavigationLink {
                            RealTimeHRView()
                        } label: {
                            Image(systemName: "heart.pulse")
                                .font(.body.weight(.semibold))
                        }
                        NavigationLink {
                            RealTimeTempView()
                        } label: {
                            Image(systemName: "thermometer")
                                .font(.body.weight(.semibold))
                        }
                    }
                }
            }
            .navigationDestination(for: MetricDetail.self) { MetricDetailView(metric: $0) }
        }
    }

    // MARK: 头部：日期导航 + 状态胶囊 + 同步

    private var header: some View {
        VStack(spacing: 10) {
            HStack {
                Button { dayOffset += 1 } label: {
                    Image(systemName: "chevron.left").font(.body.weight(.semibold))
                }
                .disabled(dayOffset >= 29)
                Spacer()
                VStack(spacing: 1) {
                    Text(dayTitle).font(.headline)
                    Text(daySubtitle).font(.caption2).foregroundColor(.secondary)
                }
                Spacer()
                Button { dayOffset -= 1 } label: {
                    Image(systemName: "chevron.right").font(.body.weight(.semibold))
                }
                .disabled(dayOffset <= 0)
            }
            .padding(.horizontal, 6)
            .padding(.top, 4)

            // 状态胶囊行
            HStack(spacing: 8) {
                statusChip {
                    Circle().fill(bleDotColor).frame(width: 7, height: 7)
                    Text(engine.bleState.description)
                }
                if let b = engine.battery {
                    statusChip(tint: b <= 20 ? .red : nil) {
                        Image(systemName: b >= 60 ? "battery.100percent" : (b >= 20 ? "battery.50percent" : "battery.25percent"))
                        Text("\(b)%")
                    }
                }
                if let t = engine.lastSync {
                    statusChip {
                        Image(systemName: "clock")
                        Text("同步 \(t.formatted(date: .omitted, time: .shortened))")
                    }
                }
                Spacer()
            }

            // 同步按钮（细胶囊）
            Button {
                Task { await engine.syncNow() }
            } label: {
                if engine.isSyncing {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("同步中…").font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                } else if engine.hrvMeasuring {
                    // HRV 测量会话独占命令通道，此时同步无法执行
                    Label("HRV 测量中…", systemImage: "waveform.ecg")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                } else {
                    Label("完整同步（含体温）", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(engine.isSyncing || engine.hrvMeasuring)

            Button {
                Task { await engine.refreshTemperatureOnly() }
            } label: {
                Label("仅重拉体温", systemImage: "thermometer")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .disabled(engine.isSyncing || engine.hrvMeasuring)

            switch engine.phase {
            case .syncing(let msg):
                Text(msg).font(.caption).foregroundColor(.secondary)
            case .failed(let msg):
                Text(msg).font(.caption).foregroundColor(.red)
            case .done:
                Text("同步完成").font(.caption).foregroundColor(.green)
            case .idle:
                EmptyView()
            }
        }
    }

    private func statusChip<Content: View>(tint: Color? = nil,
                                           @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 4) { content() }
            .font(.caption2.weight(.medium))
            .foregroundColor(tint ?? .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color(uiColor: .secondarySystemBackground)))
    }

    private var bleDotColor: Color {
        switch engine.bleState {
        case .ready: return .green
        case .connecting, .scanning: return .orange
        case .failed: return .red
        case .idle: return .gray
        }
    }

    private var dayTitle: String {
        let day = DeviceTime.localMidnight(dayOffset: dayOffset)
        if dayOffset == 0 { return "今天" }
        if dayOffset == 1 { return "昨天" }
        return day.formatted(.dateTime.month().day())
    }

    private var daySubtitle: String {
        DeviceTime.localMidnight(dayOffset: dayOffset)
            .formatted(.dateTime.weekday(.wide).month().day())
    }

    // MARK: 概览网格

    @ViewBuilder
    private func overview(_ s: DaySummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("概览")
                .font(.title3.bold())

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)],
                      spacing: 12) {
                // 心率（全天均值；与静息心率分开）
                let hrVals = (s.heartRate?.slots ?? []).filter { $0 > 0 }
                tile(.heartRate,
                     value: avgText(s.heartRate.map { _ in hrVals.map { Double($0) } } ?? []),
                     unit: "bpm",
                     sub: hrVals.isEmpty ? nil : "范围 \(hrVals.min()!)-\(hrVals.max()!) bpm",
                     points: s.heartRate.map { Self.hrPoints($0, dayStart: s.dayStart) } ?? [])

                // 静息心率
                tile(.restingHR,
                     value: s.restingHR.map { "\($0)" } ?? "—",
                     unit: "bpm",
                     sub: avgText(hrVals.map { Double($0) }, fmt: "全天均值 %.0f bpm"),
                     points: [])

                // HRV：优先展示落在睡眠块内的夜间巡测曲线，回退戒指历史 HRV
                let hrvVals = (s.hrv?.slots ?? []).filter { $0 > 0 }
                let nightHRVPoints = SyncEngine.sleepHRVSamples(
                    forWellnessDate: s.wellnessDate, samples: engine.nightSamples, records: engine.records)
                    .map { ChartPoint(id: Int($0.t.timeIntervalSince1970), date: $0.t, value: $0.v) }
                let hrvPoints = nightHRVPoints.isEmpty
                    ? (s.hrv.map { Self.hrvPoints($0, dayStart: s.dayStart) } ?? [])
                    : nightHRVPoints
                let hrvSub = nightHRVPoints.isEmpty
                    ? (hrvVals.isEmpty ? nil : "最高 \(hrvVals.max()!) ms")
                    : "夜间巡测 \(nightHRVPoints.count) 次 · 均值 \(avgText(nightHRVPoints.map(\.value))) ms"
                tile(.hrv,
                     value: avgText(hrvPoints.map(\.value)),
                     unit: "ms",
                     sub: hrvSub,
                     points: hrvPoints)

                // 睡眠心率
                tile(.sleepHR,
                     value: s.avgSleepingHR.map { String(format: "%.0f", $0) } ?? "—",
                     unit: "bpm",
                     sub: "睡眠期间均值",
                     points: DaySummary.sleepingHRPoints(s))

                // 睡眠
                let m = s.sleepStageMinutes
                tile(.sleep,
                     value: s.sleepingSeconds > 0 ? Self.durationText(s.sleepingSeconds) : "—",
                     unit: "",
                     sub: s.sleepingSeconds > 0 ? "深 \(m.deep) · 浅 \(m.light) · REM \(m.rem)" : nil,
                     points: [])

                // 压力
                let stressPts = s.pressure.map {
                    ChartPoint(id: $0.minute,
                               date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                               value: $0.value)
                }
                tile(.stress,
                     value: s.pressureAvg.map { String(format: "%.0f", $0) } ?? "—",
                     unit: "",
                     sub: stressPts.isEmpty ? nil : "最高 \(Int(stressPts.map(\.value).max() ?? 0))",
                     points: stressPts)

                // 血氧
                let spo2Vals = s.spo2.map(\.value).filter { $0 > 0 }
                tile(.spo2,
                     value: avgText(spo2Vals, fmt: "%.0f"),
                     unit: "%",
                     sub: rangeText(spo2Vals, fmt: "%.0f", suffix: "%"),
                     points: s.spo2.map {
                        ChartPoint(id: $0.minute,
                                   date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                                   value: $0.value)
                     })

                // 体温
                let tempVals = s.temperature.map(\.value).filter { $0 > 0 }
                let tempRange = rangeText(tempVals, fmt: "%.1f", suffix: "℃")
                let tempSub = tempVals.isEmpty
                    ? temperatureHint()
                    : [tempRange, temperatureHint()].compactMap { $0 }.joined(separator: "；")
                tile(.temperature,
                     value: avgText(tempVals, fmt: "%.2f"),
                     unit: "℃",
                     sub: tempSub,
                     points: s.temperature.map {
                        ChartPoint(id: $0.minute,
                                   date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                                   value: $0.value)
                     })
            }
        }
    }

    /// 概览卡片：图标 + 名称 / 大数值 / 迷你曲线
    @ViewBuilder
    private func tile(_ metric: MetricDetail, value: String, unit: String,
                      sub: String?, points: [ChartPoint]) -> some View {
        NavigationLink(value: metric) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    IconBadge(metric: metric)
                    Text(metric.rawValue)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.secondary)
                    Spacer()
                }

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(value)
                        .font(.system(.title2, design: .rounded).weight(.bold))
                    if !unit.isEmpty {
                        Text(unit).font(.caption).foregroundColor(.secondary)
                    }
                }

                if points.isEmpty {
                    Text(sub ?? " ")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                } else {
                    Chart(points) { p in
                        LineMark(x: .value("时间", p.date), y: .value(metric.rawValue, p.value))
                            .foregroundStyle(metric.color)
                            .interpolationMethod(.monotone)
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis(.hidden)
                    .frame(height: 38)
                    if let sub {
                        Text(sub)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle()
        }
        .buttonStyle(.plain)
    }

    // MARK: 近 7 天趋势（横滑）

    private var trendSection: some View {
        let days = trendDays
        return VStack(alignment: .leading, spacing: 12) {
            Text("近 7 天")
                .font(.title3.bold())

            if days.isEmpty {
                NoDataText()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        trendCard("静息心率", metric: .restingHR, points: days.compactMap { d in
                            d.restingHR.map { ChartPoint(id: d.dayOffset, date: d.dayStart, value: Double($0)) }
                        })
                        trendCard("HRV", metric: .hrv, points: days.compactMap { d in
                            d.avgHRV.map { ChartPoint(id: d.dayOffset, date: d.dayStart, value: $0) }
                        })
                        trendCard("睡眠(小时)", metric: .sleep, bars: days.map { d in
                            ChartPoint(id: d.dayOffset, date: d.dayStart, value: Double(d.sleepingSeconds) / 3600)
                        })
                        trendCard("压力", metric: .stress, points: days.compactMap { d in
                            d.pressureAvg.map { ChartPoint(id: d.dayOffset, date: d.dayStart, value: $0) }
                        })
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    @ViewBuilder
    private func trendCard(_ title: String, metric: MetricDetail,
                           points: [ChartPoint] = [], bars: [ChartPoint] = []) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                IconBadge(metric: metric, size: 22)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)
            }
            if points.isEmpty && bars.isEmpty {
                NoDataText()
            } else if !bars.isEmpty {
                Chart(bars) { p in
                    BarMark(x: .value("日", p.date), y: .value(title, p.value))
                        .foregroundStyle(metric.color)
                        .cornerRadius(3)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 64)
            } else {
                Chart(points) { p in
                    LineMark(x: .value("日", p.date), y: .value(title, p.value))
                        .foregroundStyle(metric.color)
                        .interpolationMethod(.monotone)
                    PointMark(x: .value("日", p.date), y: .value(title, p.value))
                        .foregroundStyle(metric.color)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 64)
            }
        }
        .padding(12)
        .frame(width: 180, alignment: .leading)
        .cardStyle()
    }

    private var emptyDay: some View {
        VStack(spacing: 10) {
            Image(systemName: "heart.text.square")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("当日暂无数据")
                .font(.headline)
            Text("点上方\"同步\"从戒指拉取数据，连上戒指后也会自动同步。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    // MARK: 数据源

    private func summary(for dayOffset: Int) -> DaySummary? {
        let day = DeviceTime.localMidnight(dayOffset: dayOffset)
        let key = DaySummary.dateFormatter.string(from: day)
        return engine.records.first { $0.wellnessDate == key }
    }

    /// 当天体温为空时，提示最近一次有体温的日期，避免误以为戒指没有数据。
    private func temperatureHint() -> String {
        guard let latest = engine.records.first(where: { $0.temperature.contains { $0.value > 0 } }) else {
            return "暂无体温；请点「完整同步（含体温）」重试"
        }
        return "最近有体温：\(latest.dayStart.formatted(date: .abbreviated, time: .omitted))，点左箭头查看"
    }

    /// 近 7 天（含今天）按日期升序
    private var trendDays: [DaySummary] {
        (0..<7).reversed().compactMap { summary(for: $0) }
    }

    // MARK: 取点 / 文本工具

    static func hrPoints(_ hr: DayHeartRateData, dayStart: Date) -> [ChartPoint] {
        var out: [ChartPoint] = []
        for (i, bpm) in hr.slots.enumerated() where bpm > 0 {
            out.append(ChartPoint(
                id: i,
                date: dayStart.addingTimeInterval(TimeInterval(i * hr.intervalMinutes * 60)),
                value: Double(bpm)
            ))
        }
        return out
    }

    static func hrvPoints(_ hrv: DayHRVData, dayStart: Date) -> [ChartPoint] {
        var out: [ChartPoint] = []
        for (i, v) in hrv.slots.enumerated() where v > 0 {
            out.append(ChartPoint(
                id: i,
                date: dayStart.addingTimeInterval(TimeInterval(i * 5 * 60)),
                value: Double(v)
            ))
        }
        return out
    }

    static func durationText(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        return h > 0 ? "\(h) 小时 \(m) 分" : "\(m) 分"
    }

    /// 序列均值文本（无数据返回 —）
    private func avgText(_ values: [Double], fmt: String = "%.0f") -> String {
        let vals = values.filter { $0 > 0 }
        guard !vals.isEmpty else { return "—" }
        return String(format: fmt, vals.reduce(0, +) / Double(vals.count))
    }

    /// 范围文本（无数据返回 nil）
    private func rangeText(_ values: [Double], fmt: String, suffix: String) -> String? {
        let vals = values.filter { $0 > 0 }
        guard let lo = vals.min(), let hi = vals.max() else { return nil }
        return String(format: "\(fmt)-\(fmt)\(suffix)", lo, hi)
    }
}

// MARK: - 图表数据点

struct ChartPoint: Identifiable {
    let id: Int
    let date: Date
    let value: Double
}

struct NoDataText: View {
    var body: some View {
        Text("无数据")
            .font(.caption)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 8)
    }
}

// MARK: - 睡眠分期横条（GeometryReader 自绘，跨午夜时间轴）
struct SleepStageBar: View {
    let blocks: [SleepBlock]

    var body: some View {
        if let start = blocks.map(\.start).min(),
           let end = blocks.map(\.end).max() {
            let total = max(60, end.timeIntervalSince(start))
            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { geo in
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                        let x = geo.size.width * CGFloat(b.start.timeIntervalSince(start) / total)
                        let w = max(2 as CGFloat, geo.size.width * CGFloat(b.duration / total))
                        RoundedRectangle(cornerRadius: 2)
                            .fill(color(for: b.stage))
                            .frame(width: w, height: 18)
                            .offset(x: x, y: (geo.size.height - 18) / 2)
                    }
                }
                .frame(height: 18)

                HStack {
                    Text(start.formatted(date: .omitted, time: .shortened))
                    Spacer()
                    Text(end.formatted(date: .omitted, time: .shortened))
                }
                .font(.caption2)
                .foregroundColor(.secondary)

                HStack(spacing: 14) {
                    legend(.deep, "深睡")
                    legend(.light, "浅睡")
                    legend(.rem, "REM")
                    legend(.awake, "清醒")
                }
                .font(.caption2)
            }
        }
    }

    private func legend(_ stage: SleepStage, _ label: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color(for: stage))
                .frame(width: 10, height: 10)
            Text(label)
        }
    }

    private func color(for stage: SleepStage) -> Color {
        switch stage {
        case .deep: return .indigo
        case .light: return .blue
        case .rem: return .purple
        case .awake: return .orange
        case .unspecified: return .gray
        }
    }
}
