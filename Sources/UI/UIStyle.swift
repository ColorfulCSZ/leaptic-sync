import SwiftUI

// MARK: - 设计系统（参考 Apple 健康卡片风格）
// 统一卡片背景、指标配色图标、彩色图标徽章

/// 卡片背景：大圆角 + 分组底色 + 轻阴影
struct CardBackground: ViewModifier {
    var cornerRadius: CGFloat = 18
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    .shadow(color: .black.opacity(0.05), radius: 8, y: 2)
            )
    }
}

extension View {
    func cardStyle(_ cornerRadius: CGFloat = 18) -> some View {
        modifier(CardBackground(cornerRadius: cornerRadius))
    }
}

extension MetricDetail {
    /// SF 图标（配色复用 MetricDetail.color）
    var icon: String {
        switch self {
        case .heartRate: return "waveform.path.ecg"
        case .restingHR: return "heart.fill"
        case .hrv: return "waveform.path"
        case .sleepHRV: return "waveform.path.ecg.rectangle"
        case .sleepHR: return "moon.zzz.fill"
        case .sleep: return "bed.double.fill"
        case .stress: return "gauge"
        case .spo2: return "lungs.fill"
        case .temperature: return "thermometer"
        }
    }
}

/// 彩色圆角图标徽章
struct IconBadge: View {
    let metric: MetricDetail
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: metric.icon)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.32).fill(metric.color))
    }
}
