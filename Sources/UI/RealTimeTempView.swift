import SwiftUI

// MARK: - 实时体温测量页（opcode 105/106，type 11）
// 进入页面自动开始一次约 30 秒测量；离开自动停止并释放通知通道。
struct RealTimeTempView: View {
    @EnvironmentObject var engine: SyncEngine
    @State private var pulsing = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            ZStack {
                Circle()
                    .fill(Color.orange.opacity(0.08))
                    .frame(width: 180, height: 180)
                Circle()
                    .fill(Color.orange.opacity(0.12))
                    .frame(width: 130, height: 130)
                Image(systemName: "thermometer")
                    .font(.system(size: 56))
                    .foregroundColor(.orange)
                    .scaleEffect(engine.tempMeasuring && pulsing ? 1.08 : 1.0)
                    .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true),
                               value: pulsing)
            }

            Group {
                if engine.bleState != .ready {
                    Text("戒指未连接")
                        .font(.title3).foregroundColor(.secondary)
                    Text("到「设备」页连接后回到本页重试")
                        .font(.footnote).foregroundColor(.secondary)
                } else if engine.tempMeasuring {
                    VStack(spacing: 6) {
                        Text("测量中…")
                            .font(.title3).foregroundColor(.secondary)
                        if let ends = engine.tempSessionEndsAt {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                Text("约 \(max(0, Int(ends.timeIntervalSinceNow.rounded()))) 秒后出结果")
                                    .font(.subheadline).foregroundColor(.secondary)
                            }
                        }
                        Text("请保持戒指佩戴贴合，不要取下")
                            .font(.footnote).foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                } else if let value = engine.realTimeTemp {
                    Text(String(format: "%.1f", value))
                        .font(.system(size: 72, weight: .bold, design: .rounded).monospacedDigit())
                    Text("℃").font(.subheadline).foregroundColor(.secondary)
                } else {
                    Text("实时体温")
                        .font(.title3).foregroundColor(.secondary)
                    Text("点下方按钮开始一次测量")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }

            if let result = engine.tempLastResult {
                Text(result)
                    .font(.footnote)
                    .foregroundColor(engine.realTimeTemp == nil ? .red : .secondary)
                    .multilineTextAlignment(.center)
            }

            Spacer()

            Button {
                if engine.tempMeasuring {
                    engine.stopManualTemperature()
                } else {
                    engine.startManualTemperature()
                }
            } label: {
                Label(engine.tempMeasuring ? "停止测量" : "开始测量（约 30 秒）",
                      systemImage: engine.tempMeasuring ? "stop.circle.fill" : "play.circle.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(engine.tempMeasuring ? .red : .orange)
            .disabled(engine.bleState != .ready || engine.isSyncing)

            Text("测量期间不会执行同步；离开本页会自动停止。")
                .font(.caption2).foregroundColor(.secondary)
        }
        .padding()
        .navigationTitle("实时体温")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            pulsing = true
            engine.startManualTemperature()
        }
        .onDisappear { engine.stopManualTemperature() }
    }
}
