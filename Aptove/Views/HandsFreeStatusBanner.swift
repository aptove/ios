import SwiftUI

struct HandsFreeStatusBanner: View {
    let state: HandsFreeState
    let turnCount: Int
    let stateLabel: String
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            stateIndicator
            Text(stateLabel)
                .font(.subheadline.bold())
                .foregroundStyle(.primary)
            Spacer()
            if turnCount > 0 {
                Text("\(turnCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Button(action: onStop) {
                Image(systemName: "stop.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    @ViewBuilder
    private var stateIndicator: some View {
        switch state {
        case .listening:
            PulsingDot(color: .green)
        case .processing, .correcting, .sending:
            ProgressView()
                .controlSize(.small)
        case .speaking:
            PulsingDot(color: .blue)
        case .paused:
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(.orange)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        default:
            EmptyView()
        }
    }
}

private struct PulsingDot: View {
    let color: Color
    @State private var isPulsing = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .scaleEffect(isPulsing ? 1.3 : 1.0)
            .opacity(isPulsing ? 0.7 : 1.0)
            .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: isPulsing)
            .onAppear { isPulsing = true }
    }
}
