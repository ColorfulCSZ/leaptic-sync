import Foundation
import SwiftUI
import Charts

// MARK: - 健康面板
// 日期切换 + 指标卡片（心率 / 静息心率 / HRV / 睡眠 / 压力 / 血氧·体温占位）+ 7 天趋势
// 卡片可点进 MetricDetailView（日/周/月详情）；图表用 Swift Charts（iOS 16）
// 睡眠分期为自绘横条（跨午夜时间轴）；步数仅同步落盘（写 HealthKit），不在 UI 展示
struct HealthView: View {
    @EnvironmentObject var engine: SyncEngine

    /// 0 = 今天，1 = 昨天……（协议按 dayOffset 补拉，最多 29 天）
    @State private var dayOffset = 0
    /// 心率采集间隔（设置页修改，这里只展示）
    @AppStorage(LocalStore.Key.hrIntervalMinutes.rawValue) private var hrIntervalMinutes = 5

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    statusBar
                    dayPicker

                    if let s = summary(for: dayOffset) {
                        dayCards(s)
                    } else {
                        emptyDay
                    }

                    trendSection
                }
                .padding()
            }
            .navigationTitle("健康")
            .navigationDestination(for: MetricDetail.self) { MetricDetailView(metric: $0) }
        }
    }

    // MARK: 顶部常驻状态条（连接状态 + 上次同步 + 同步按钮，无须去设备页）

    private var statusBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(bleDotColor)
                    .frame(width: 8, height: 8)
                Text(engine.bleState.description)
                    .font(.subheadline)
                if let b = engine.battery {
                    Label("\(b)%", systemImage: b >= 60 ? "battery.100percent" : (b >= 20 ? "battery.50percent" : "battery.25percent"))
                        .font(.caption)
                        .foregroundColor(b <= 20 ? .red : .secondary)
                }
                Spacer()
                if let t = engine.lastSync {
                    Text("上次同步 \(t.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("尚未同步")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Button {
                Task { await engine.syncNow() }
            } label: {
                if engine.isSyncing {
                    HStack {
                        ProgressView()
                        Text("同步中…")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(engine.isSyncing)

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
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
    }

    private var bleDotColor: Color {
        switch engine.bleState {
        case .ready: return .green
        case .connecting, .scanning: return .orange
        case .failed: return .red
        case .idle: return .gray
        }
    }

    // MARK: 顶部日期切换

    private var dayPicker: some View {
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

    // MARK: 当日卡片（点卡片进详情）

    @ViewBuilder
    private func dayCards(_ s: DaySummary) -> some View {
        // 心率：全天曲线 + 均值/最高/最低（与静息心率是两个指标）
        detailLink(.heartRate) {
            HealthCard(title: "心率",
                       value: s.hrStats.map { String(format: "%.0f bpm", $0.avg) } ?? "—") {
                let points = s.heartRate.map { Self.hrPoints($0, dayStart: s.dayStart) } ?? []
                if points.isEmpty {
                    NoDataText()
                } else {
                    Chart(points) { p in
                        LineMark(x: .value("时间", p.date), y: .value("bpm", p.value))
                            .foregroundStyle(.red)
                            .interpolationMethod(.monotone)
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis(.hidden)
                    .frame(height: 110)
                }
                if let st = s.hrStats {
                    Text("最高 \(st.max) · 最低 \(st.min) · 均值 \(String(format: "%.0f", st.avg)) bpm（采集间隔 \(hrIntervalMinutes) 分钟）")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }

        // 静息心率：单独卡片（Apple 健康口径：睡眠期心率均值）
        detailLink(.restingHR) {
            HealthCard(title: "静息心率",
                       value: s.restingHR.map { "\($0) bpm" } ?? "—") {
                let pts = trendDays.compactMap { d in
                    d.restingHR.map { ChartPoint(id: d.dayOffset, date: d.dayStart, value: Double($0)) }
                }
                if pts.count >= 2 {
                    Chart(pts) { p in
                        LineMark(x: .value("日", p.date), y: .value("bpm", p.value))
                            .foregroundStyle(.pink)
                            .interpolationMethod(.monotone)
                        PointMark(x: .value("日", p.date), y: .value("bpm", p.value))
                            .foregroundStyle(.pink)
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis(.hidden)
                    .frame(height: 60)
                }
                Text("口径：睡眠期心率均值（无睡眠时取全天最低滑动均值）；曲线为近 7 天")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }

        // HRV
        detailLink(.hrv) {
            HealthCard(title: "HRV（SDNN）",
                       value: s.avgHRV.map { String(format: "%.0f ms", $0) } ?? "—") {
                if let hrv = s.hrv {
                    let points = Self.hrvPoints(hrv, dayStart: s.dayStart)
                    if points.isEmpty {
                        NoDataText()
                    } else {
                        Chart(points) { p in
                            LineMark(x: .value("时间", p.date), y: .value("ms", p.value))
                                .foregroundStyle(.purple)
                                .interpolationMethod(.monotone)
                        }
                        .chartXAxis(.hidden)
                        .chartYAxis(.hidden)
                        .frame(height: 110)
                        let vals = hrv.slots.filter { $0 > 0 }
                        if let mx = vals.max(), let mn = vals.min() {
                            Text("最高 \(mx) · 最低 \(mn) ms")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                } else {
                    NoDataText()
                }
            }
        }

        // 睡眠
        detailLink(.sleep) {
            HealthCard(title: "睡眠",
                       value: s.sleepingSeconds > 0 ? Self.durationText(s.sleepingSeconds) : "—") {
                if s.sleepBlocks.isEmpty {
                    NoDataText()
                } else {
                    SleepStageBar(blocks: s.sleepBlocks)
                    let m = s.sleepStageMinutes
                    Text("深睡 \(m.deep) 分 · 浅睡 \(m.light) 分 · REM \(m.rem) 分 · 清醒 \(m.awake) 分")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if let start = s.sleepBlocks.map(\.start).min(),
                       let end = s.sleepBlocks.map(\.end).max() {
                        Text("入睡 \(start.formatted(date: .omitted, time: .shortened)) · 醒来 \(end.formatted(date: .omitted, time: .shortened))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }

        // 压力
        detailLink(.stress) {
            HealthCard(title: "压力",
                       value: s.pressureAvg.map { String(format: "%.0f", $0) } ?? "—") {
                let points = s.pressure.map {
                    ChartPoint(id: $0.minute,
                               date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                               value: $0.value)
                }
                if points.isEmpty {
                    NoDataText()
                } else {
                    Chart(points) { p in
                        LineMark(x: .value("时间", p.date), y: .value("压力", p.value))
                            .foregroundStyle(.orange)
                            .interpolationMethod(.monotone)
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis(.hidden)
                    .frame(height: 110)
                    let vals = s.pressure.map(\.value)
                    if let mx = vals.max(), let mn = vals.min() {
                        Text("最高 \(String(format: "%.0f", mx)) · 最低 \(String(format: "%.0f", mn))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }

        // 血氧（legacy 历史通道，小时级；随完整同步自动补上）
        detailLink(.spo2) {
            HealthCard(title: "血氧",
                       value: avgText(s.spo2, fmt: "%.0f %%")) {
                let points = s.spo2.map {
                    ChartPoint(id: $0.minute,
                               date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                               value: $0.value)
                }
                if points.isEmpty {
                    Text("暂无数据（随完整同步自动补上）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Chart(points) { p in
                        LineMark(x: .value("时间", p.date), y: .value("%", p.value))
                            .foregroundStyle(.teal)
                            .interpolationMethod(.monotone)
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis(.hidden)
                    .frame(height: 110)
                    let vals = s.spo2.map(\.value)
                    if let mx = vals.max(), let mn = vals.min() {
                        Text("最高 \(String(format: "%.0f", mx))% · 最低 \(String(format: "%.0f", mn))%")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }

        // 体温（legacy 历史通道，30 分钟级）
        detailLink(.temperature) {
            HealthCard(title: "体温",
                       value: avgText(s.temperature, fmt: "%.2f ℃")) {
                let points = s.temperature.map {
                    ChartPoint(id: $0.minute,
                               date: s.dayStart.addingTimeInterval(TimeInterval($0.minute * 60)),
                               value: $0.value)
                }
                if points.isEmpty {
                    Text("暂无数据（随完整同步自动补上）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Chart(points) { p in
                        LineMark(x: .value("时间", p.date), y: .value("℃", p.value))
                            .foregroundStyle(.brown)
                            .interpolationMethod(.monotone)
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis(.hidden)
                    .frame(height: 110)
                    let vals = s.temperature.map(\.value)
                    if let mx = vals.max(), let mn = vals.min() {
                        Text("最高 \(String(format: "%.1f", mx))℃ · 最低 \(String(format: "%.1f", mn))℃")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    /// 序列均值文本（无数据返回 —）
    private func avgText(_ values: [TimedValue], fmt: String) -> String {
        let vals = values.map(\.value).filter { $0 > 0 }
        guard !vals.isEmpty else { return "—" }
        return String(format: fmt, vals.reduce(0, +) / Double(vals.count))
    }

    private func detailLink<Content: View>(_ metric: MetricDetail,
                                           @ViewBuilder content: () -> Content) -> some View {
        NavigationLink(value: metric) { content() }
            .buttonStyle(.plain)
    }

    private var emptyDay: some View {
        VStack(spacing: 8) {
            Image(systemName: "heart.text.square")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("当日暂无数据")
                .font(.headline)
            Text("点上方\"立即同步\"，从戒指拉取心率 / HRV / 睡眠 / 压力；连上戒指后也会自动同步。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }

    // MARK: 7 天趋势

    private var trendSection: some View {
        let days = trendDays
        return VStack(alignment: .leading, spacing: 12) {
            Text("近 7 天趋势")
                .font(.headline)
                .padding(.top, 8)

            if days.isEmpty {
                NoDataText()
            } else {
                HStack(spacing: 12) {
                    trendCard("静息心率", color: .red, points: days.compactMap { d in
                        d.restingHR.map { ChartPoint(id: d.dayOffset, date: d.dayStart, value: Double($0)) }
                    })
                    trendCard("HRV", color: .purple, points: days.compactMap { d in
                        d.avgHRV.map { ChartPoint(id: d.dayOffset, date: d.dayStart, value: $0) }
                    })
                }
                HStack(spacing: 12) {
                    trendCard("睡眠(小时)", color: .blue, bars: days.map { d in
                        ChartPoint(id: d.dayOffset, date: d.dayStart, value: Double(d.sleepingSeconds) / 3600)
                    })
                    trendCard("压力", color: .orange, points: days.compactMap { d in
                        d.pressureAvg.map { ChartPoint(id: d.dayOffset, date: d.dayStart, value: $0) }
                    })
                }
            }
        }
    }

    @ViewBuilder
    private func trendCard(_ title: String, color: Color,
                           points: [ChartPoint] = [], bars: [ChartPoint] = []) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            if points.isEmpty && bars.isEmpty {
                NoDataText()
            } else if !bars.isEmpty {
                Chart(bars) { p in
                    BarMark(x: .value("日", p.date), y: .value(title, p.value))
                        .foregroundStyle(color)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 80)
            } else {
                Chart(points) { p in
                    LineMark(x: .value("日", p.date), y: .value(title, p.value))
                        .foregroundStyle(color)
                        .interpolationMethod(.monotone)
                    PointMark(x: .value("日", p.date), y: .value(title, p.value))
                        .foregroundStyle(color)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 80)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
    }

    // MARK: 数据源

    private func summary(for dayOffset: Int) -> DaySummary? {
        let day = DeviceTime.localMidnight(dayOffset: dayOffset)
        let key = DaySummary.dateFormatter.string(from: day)
        return engine.records.first { $0.wellnessDate == key }
    }

    /// 近 7 天（含今天）按日期升序
    private var trendDays: [DaySummary] {
        (0..<7).reversed().compactMap { summary(for: $0) }
    }

    // MARK: 取点工具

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
}

// MARK: - 图表数据点

struct ChartPoint: Identifiable {
    let id: Int
    let date: Date
    let value: Double
}

// MARK: - 卡片容器

struct HealthCard<Content: View>: View {
    let title: String
    let value: String
    private let content: Content

    init(title: String, value: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.value = value
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                Text(value)
                    .font(.title3.bold())
            }
            content
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
    }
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
