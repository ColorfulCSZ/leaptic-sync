import SwiftUI
import UIKit

// MARK: - HRV 测量页（opcode 105/106 type-10 会话，规格 §5.8）
// 进入页面自动开始一次 80 秒测量会话，离开自动停止。
// 页面同时展示夜间巡测（睡眠期自动测量）的最近样本。
struct HrvMeasureView: View {
    @EnvironmentObject var engine: SyncEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 8)

            // 当前值
            Group {
                if engine.bleState != .ready {
                    VStack(spacing: 6) {
                        Text("戒指未连接")
                            .font(.title3).foregroundColor(.secondary)
                        Text("到「设备」页连接后回到本页重试")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                } else if engine.hrvMeasuring {
                    VStack(spacing: 6) {
                        if let v = engine.hrvLive {
                            Text("\(v)")
                                .font(.system(size: 72, weight: .bold, design: .rounded).monospacedDigit())
                            Text("ms").font(.subheadline).foregroundColor(.secondary)
                        } else {
                            Text("测量中…")
                                .font(.title3).foregroundColor(.secondary)
                        }
                        if let bpm = engine.hrvLiveBPM {
                            Label("\(bpm) BPM", systemImage: "heart.fill")
                                .font(.subheadline).foregroundColor(.red)
                        }
                        if let ends = engine.hrvSessionEndsAt {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                Text("剩余 \(max(0, Int(ends.timeIntervalSinceNow.rounded()))) 秒")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                } else if let v = engine.hrvLive {
                    VStack(spacing: 6) {
                        Text("\(v)")
                            .font(.system(size: 72, weight: .bold, design: .rounded).monospacedDigit())
                        Text("ms（上次会话）").font(.subheadline).foregroundColor(.secondary)
                    }
                } else {
                    Text("HRV")
                        .font(.title3).foregroundColor(.secondary)
                }
            }

            // 流式曲线
            streamChart
                .frame(height: 64)
                .padding(.horizontal, 8)

            // 控制按钮
            Button {
                if engine.hrvMeasuring {
                    engine.stopHRVMeasure()
                } else {
                    engine.startHRVMeasure()
                }
            } label: {
                Label(
                    engine.hrvMeasuring ? "停止" : "开始测量（80 秒）",
                    systemImage: engine.hrvMeasuring ? "stop.circle.fill" : "play.circle.fill"
                )
                .font(.headline)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(engine.hrvMeasuring ? .red : .indigo)
            .disabled(engine.bleState != .ready || engine.isSyncing)

            if let r = engine.hrvLastResult {
                Text(r).font(.footnote).foregroundColor(.secondary)
            }

            Spacer(minLength: 8)

            // 夜间巡测样本
            nightSection
        }
        .padding()
        .navigationTitle("HRV 测量")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            engine.startHRVMeasure()
        }
        .onDisappear {
            // 夜间巡测会话不在本页生命周期内，退出页面不打断它
            if engine.hrvMeasuring, !engine.hrvSessionIsNight {
                engine.stopHRVMeasure()
            }
        }
    }

    /// 会话流式曲线（简单折线，实时增长）
    @ViewBuilder
    private var streamChart: some View {
        GeometryReader { geo in
            let pts = engine.hrvStream
            if pts.count >= 2 {
                let values = pts.map(\.v)
                let lo = Double(max(0, values.min()! - 5))
                let hi = Double(values.max()! + 5)
                Path { p in
                    for (i, pt) in pts.enumerated() {
                        let x = geo.size.width * CGFloat(i) / CGFloat(max(1, pts.count - 1))
                        let y = geo.size.height - 8 - CGFloat((Double(pt.v) - lo) / max(1, hi - lo)) * (geo.size.height - 16)
                        if i == 0 { p.move(to: CGPoint(x: x, y: y)) }
                        else { p.addLine(to: CGPoint(x: x, y: y)) }
                    }
                }
                .stroke(Color.indigo, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            } else {
                Text(engine.hrvMeasuring ? "采集中…" : "开始测量后显示实时曲线")
                    .font(.caption).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func copyNightSamples() {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let text = engine.nightSamples.map { s in
            "\(f.string(from: s.t))\t\(Int(s.v))ms\t\(s.frames)帧"
        }.joined(separator: "\n")
        UIPasteboard.general.string = text.isEmpty ? "暂无夜间样本" : text
    }

    /// 夜间巡测最近样本列表
    @ViewBuilder
    private var nightSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("睡眠期自动测量", systemImage: "moon.zzz.fill")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button {
                    copyNightSamples()
                } label: {
                    Text("复制样本").font(.caption)
                }
                NavigationLink {
                    NightPatrolHelpView()
                } label: {
                    Text("说明").font(.caption)
                }
            }
            .foregroundColor(.indigo)

            let recent = Array(engine.nightSamples.suffix(6).reversed())
            if recent.isEmpty {
                Text("暂无夜间样本。在「设备 → 睡眠 HRV 巡测」开启后，睡眠时间窗内每 30 分钟自动测一次。")
                    .font(.caption).foregroundColor(.secondary)
            } else {
                ForEach(recent, id: \.t) { s in
                    HStack {
                        Text(s.t.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Text("\(Int(s.v)) ms")
                            .font(.caption.weight(.medium).monospacedDigit())
                        Text("· \(s.frames) 帧")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .background(Color.indigo.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - 夜间巡测说明
struct NightPatrolHelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("为什么睡眠期 HRV 值得更密地测？")
                    .font(.headline)
                Text("戒指后台 HRV 采样间隔由固件固定（实测约每小时 1 点），睡眠期的 HRV 变化趋势会被严重稀释。夜间巡测在睡眠时间窗内每 15/30/60 分钟自动发起一次官方同款测量会话；真机约 54 秒算出结果，150 秒只是容忍迟到值的上限。")
                Text("准确性保障")
                    .font(.headline)
                VStack(alignment: .leading, spacing: 6) {
                    Label("睡眠时身体静止、佩戴贴合，恰是 PPG 测量质量最好的场景", systemImage: "checkmark.circle")
                    Label("会话报出的 HRV 值有 1 个即有效，多次则取中位数", systemImage: "checkmark.circle")
                    Label("异常值（<10 或 >200 ms）整段丢弃不写入", systemImage: "checkmark.circle")
                    Label("样本带精确时间窗写入 Apple 健康；不覆盖戒指自身历史，用于 Intervals 上传时优先采用", systemImage: "checkmark.circle")
                }
                .font(.subheadline)
                Text("限制说明")
                    .font(.headline)
                Text("iOS 对后台蓝牙唤醒有系统级调度，无法保证每次都准时开测；巡测由戒指的每分钟心跳帧驱动，App 被系统休眠时会漏测，漏掉的时段由戒指自身的小时级采样兜底，数据不丢。白天挂后台时建议偶尔打开 App 一次。")
                Text("心率精度：睡眠期心率由戒指按「心率采集间隔」自动记录（设置里可选 1 分钟，最细），随每次同步写入 Apple 健康，无需额外操作。")
                    .foregroundColor(.secondary)
            }
            .padding()
        }
        .navigationTitle("夜间巡测说明")
        .navigationBarTitleDisplayMode(.inline)
    }
}
