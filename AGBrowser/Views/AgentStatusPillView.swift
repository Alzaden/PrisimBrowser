import SwiftUI

/// Slim floating Sparkle status pill (adaptive Light/Dark material) shown while the agent is actively taking over, plus completion/error banners.
struct AgentStatusPillView: View {
    @ObservedObject var controller: AgentTakeoverController
    let onOpenDetails: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 8) {
            if controller.isRunning {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        MayoBadge(size: 24)

                        Text(controller.statusText)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        ProgressView()
                            .controlSize(.small)
                            .tint(MayoStyle.tint)

                        Button(action: {
                            controller.stopTakeover()
                        }) {
                            Text("Stop")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Color.red)
                                .clipShape(Capsule())
                        }
                        .accessibilityLabel("Stop Sparkle Agent")
                    }

                    if !controller.currentReasoning.isEmpty {
                        Text(controller.currentReasoning)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(MayoStyle.tint.opacity(0.35), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.4 : 0.14), radius: 14, x: 0, y: 6)
                .padding(.horizontal, 16)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if let completion = controller.completionMessage {
                bannerView(
                    icon: "sparkles",
                    tint: .green,
                    message: completion,
                    showDetailsButton: true
                )
            } else if let error = controller.errorMessage {
                bannerView(
                    icon: "exclamationmark.triangle.fill",
                    tint: .orange,
                    message: error,
                    showDetailsButton: !controller.stepLogs.isEmpty
                )
            }
        }
    }

    @ViewBuilder
    private func bannerView(icon: String, tint: Color, message: String, showDetailsButton: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(tint)
                .font(.system(size: 16))

            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(3)

            Spacer(minLength: 4)

            if showDetailsButton {
                Button("Details") {
                    onOpenDetails()
                }
                .font(.caption.weight(.bold))
                .foregroundColor(MayoStyle.tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(MayoStyle.tint.opacity(colorScheme == .dark ? 0.22 : 0.12))
                .clipShape(Capsule())
            }

            Button(action: {
                withAnimation {
                    controller.dismissBanner()
                }
            }) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
                    .font(.system(size: 16))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(tint.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.4 : 0.14), radius: 14, x: 0, y: 6)
        .padding(.horizontal, 16)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}
