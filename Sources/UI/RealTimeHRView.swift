import SwiftUI

// MARK: - 实时心率测量页（opcode 30：payload[0]=1 开始 / 0 停止，流帧 payload[0]=状态 payload[1]=BPM）
// 进入页面自动开始测量，离开自动停止并释放通知通道。
struct RealTimeHRView: View {
    @EnvironmentObject var engine: SyncEngine

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            ZStack {
                Circle()
                    .fill(Color.red.opacity(0.08))
                    .frame(width: 180, height: 180)
                Circle()
                    .fill(Color.red.opacity(0.12))
                    .frame(width: 130, height: 130)
                Image(systemName: "heart.fill")
                    .font(.system(size: 56))
                    .foregroundColor(.red)
                    .scaleEffect(pulsing ? 1.12 : 0.95)
                    .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulsing)
            }

            Group {
                if engine.bleState != .ready {
                    Text("戒指未连接")
                        .font(.title3).foregroundColor(.secondary)
                    Text("到「设备」页连接后回到本页重试")
                        .font(.footnote).foregroundColor(.secondary)
                } else if let bpm = engine.realTimeHR {
                    Text("\(bpm)")
                        .font(.system(size: 72, weight: .bold, design: .rounded).monospacedDigit())
                    Text("BPM")
                        .font(.subheadline).foregroundColor(.secondary)
                } else {
                    Text("测量中…")
                        .font(.title3).foregroundColor(.secondary)
                    Text("请佩戴戒指并保持手臂放松、贴近身体")
                        .font(.footnote).foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
            }

            Spacer()

            Text("测量实时进行，离开本页自动停止。")
                .font(.caption2).foregroundColor(.secondary)
        }
        .padding()
        .navigationTitle("实时心率")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            pulsing = true
            engine.startRealTimeHR()
        }
        .onDisappear { engine.stopRealTimeHR() }
    }

    @State private var pulsing = false
}
