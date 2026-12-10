import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// A file transfer on the Lock Screen, in Notification Center and in the
/// Dynamic Island: Porthole's direction, the file and how far it is, a ring
/// with the progress, and Stop.
struct TransferLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransferActivityAttributes.self) { context in
            // Like a notification: Porthole's icon, the file, who it's with
            // and how far it is (never cut), then the ring with Stop.
            HStack(spacing: 12) {
                Image("PortholeWidgetMark")
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .padding(8)
                    .frame(width: 38, height: 38)
                    .environment(\.colorScheme, .dark)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.incoming ? "Receiving files" : "Sending files")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if !context.state.amount.isEmpty {
                        Text(context.state.amount)
                            .lineLimit(1)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                Spacer(minLength: 6)
                StopRing(fraction: context.state.fraction, incoming: context.attributes.incoming,
                         presentationID: context.attributes.presentationID, size: 34)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .activityBackgroundTint(Color.black.opacity(0.45))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.attributes.incoming ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(PortholeColors.onDark)
                        .accessibilityHidden(true)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    StopRing(fraction: context.state.fraction, incoming: context.attributes.incoming,
                             presentationID: context.attributes.presentationID, size: 34)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.incoming ? "Receiving files" : "Sending files").font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.amount)
                        .lineLimit(1)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } compactLeading: {
                Image(systemName: context.attributes.incoming ? "arrow.down" : "arrow.up")
                    .foregroundStyle(PortholeColors.onDark)
                    .accessibilityHidden(true)
            } compactTrailing: {
                Ring(fraction: context.state.fraction, size: 18)
            } minimal: {
                Ring(fraction: context.state.fraction, size: 18)
            }
        }
    }
}

/// How far it is, as a ring.
private struct Ring: View {
    let fraction: Double
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.22), lineWidth: size / 9)
            Circle()
                .trim(from: 0, to: max(0.02, min(1, fraction)))
                .stroke(PortholeColors.onDark, style: StrokeStyle(lineWidth: size / 9, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityLabel("\(Int((fraction * 100).rounded())) percent")
    }
}

/// The ring with Stop in the middle, as iOS's own transfers show it.
private struct StopRing: View {
    let fraction: Double
    let incoming: Bool
    let presentationID: String?
    let size: CGFloat

    var body: some View {
        Button(intent: StopTransferIntent(incoming: incoming, presentationID: presentationID ?? "")) {
            ZStack {
                Ring(fraction: fraction, size: size)
                RoundedRectangle(cornerRadius: 2)
                    .fill(.white)
                    .frame(width: size / 4, height: size / 4)
            }
        }
        .buttonStyle(.plain)
        .disabled(presentationID == nil)
        .accessibilityLabel(incoming ? "Stop receiving" : "Stop sending")
    }
}
