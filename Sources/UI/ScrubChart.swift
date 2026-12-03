import SwiftUI
import Charts

// MARK: - 详情页可点按曲线
// 点按 / 拖动吸附最近数据点：竖线 + 高亮点 + 顶部「时间 + 数值」气泡。
// iOS 16 兼容：chartOverlay 用 preferenceKey 版本（不带 key 的简化版是 iOS 17+ 才有）。
private struct ScrubOverlayKey: PreferenceKey {
    static var defaultValue: Bool = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct ScrubChart: View {
    let points: [ChartPoint]
    let color: Color
    let unit: String
    /// 柱状图（睡眠周/月视图）
    var barStyle = false
    /// 在数据点上画圆点（周/月折线）
    var showPoints = false
    /// 参考线（静息心率阈值线）
    var rule: (value: Double, color: Color)? = nil
    /// 日视图时间显示 HH:mm，周/月显示 MM/dd
    var dayView = true

    @State private var selected: ChartPoint?

    var body: some View {
        Chart {
            if let r = rule {
                RuleMark(y: .value("参考线", r.value))
                    .foregroundStyle(r.color.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            if barStyle {
                ForEach(points) { p in
                    BarMark(x: .value("日", p.date), y: .value("数值", p.value))
                        .foregroundStyle(color)
                }
            } else {
                ForEach(points) { p in
                    LineMark(x: .value("时间", p.date), y: .value("数值", p.value))
                        .foregroundStyle(color)
                        .interpolationMethod(.monotone)
                }
                if showPoints {
                    ForEach(points) { p in
                        PointMark(x: .value("时间", p.date), y: .value("数值", p.value))
                            .foregroundStyle(color)
                            .symbolSize(30)
                    }
                }
            }
            if let s = selected {
                RuleMark(x: .value("选中", s.date))
                    .foregroundStyle(.gray.opacity(0.55))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                PointMark(x: .value("选中", s.date), y: .value("选中值", s.value))
                    .foregroundStyle(color)
                    .symbolSize(80)
            }
        }
        .frame(height: 220)
        .chartOverlay(preferenceKey: ScrubOverlayKey.self) { _, proxy in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { g in
                                selected = Self.nearest(toX: g.location.x, in: points, proxy: proxy)
                            }
                    )
                if let s = selected {
                    VStack(spacing: 2) {
                        Text(Self.timeText(s.date, dayView: dayView))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                        Text(Self.valueText(s.value, unit: unit))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundColor(color)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.ultraThinMaterial))
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
        .onChange(of: pointIds) { _ in selected = nil }
    }

    private var pointIds: [Int] { points.map(\.id) }

    // MARK: 私有

    /// 手指 x 位置 → 最近数据点（ChartProxy.position(for:) 单轴版本，iOS 16.0+）
    private static func nearest(toX x: CGFloat, in points: [ChartPoint], proxy: ChartProxy) -> ChartPoint? {
        var best: (point: ChartPoint, dist: CGFloat)?
        for p in points {
            guard let pos = proxy.position(for: p.date) else { continue }
            let d = abs(pos.x - x)
            if best == nil || d < best!.dist { best = (p, d) }
        }
        guard let hit = best, hit.dist < 30 else { return nil }
        return hit.point
    }

    private static func timeText(_ date: Date, dayView: Bool) -> String {
        let f = DateFormatter()
        f.dateFormat = dayView ? "HH:mm" : "MM/dd"
        return f.string(from: date)
    }

    private static func valueText(_ v: Double, unit: String) -> String {
        let num = unit == "℃" ? String(format: "%.1f", v) : String(format: "%.0f", v)
        return unit.isEmpty ? num : "\(num) \(unit)"
    }
}
