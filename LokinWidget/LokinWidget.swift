import ActivityKit
import SwiftUI
import WidgetKit

@main
struct LokinWidgetBundle: WidgetBundle {
    @WidgetBundleBuilder
    var body: some Widget {
        if #available(iOSApplicationExtension 16.1, *) {
            LokinFocusLiveActivity()
        }
    }
}

@available(iOSApplicationExtension 16.1, *)
private struct LokinFocusLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LokinFocusActivityAttributes.self) { context in
            LokinLiveActivityLockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.86))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Text("🎯")
                        .font(.title)
                }

                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.sessionName)
                            .font(.headline)
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            Text(context.state.sessionEndsAt, style: .timer)
                                .monospacedDigit()
                            Text("remaining")
                        }
                        .font(.caption)
                    }
                }

                DynamicIslandExpandedRegion(.bottom) {
                    ProgressView(
                        timerInterval: context.state.sessionStartedAt...context.state.sessionEndsAt,
                        countsDown: false
                    )
                    .tint(.green)
                }
            } compactLeading: {
                Text("🎯")
            } compactTrailing: {
                Text(context.state.sessionEndsAt, style: .timer)
                    .monospacedDigit()
                    .font(.caption2)
            } minimal: {
                Text("🎯")
            }
        }
    }
}

@available(iOSApplicationExtension 16.1, *)
private struct LokinLiveActivityLockScreenView: View {
    let context: ActivityViewContext<LokinFocusActivityAttributes>

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [.green, .blue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )

                    Text("🎯")
                        .font(.system(size: 34))
                }
                .frame(width: 58, height: 58)

                VStack(alignment: .leading, spacing: 4) {
                    Text(context.attributes.sessionName)
                        .font(.title3.weight(.bold))
                        .foregroundColor(.white)

                    HStack(spacing: 4) {
                        Text(context.state.sessionEndsAt, style: .timer)
                            .monospacedDigit()
                        Text("remaining")
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white.opacity(0.76))

                    Text(context.state.statusText)
                        .font(.caption)
                        .foregroundColor(context.state.pickupDetected ? .red : .white.opacity(0.68))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }

            ProgressView(
                timerInterval: context.state.sessionStartedAt...context.state.sessionEndsAt,
                countsDown: false
            )
            .tint(.green)

            HStack {
                Text("Pickups \(context.state.pickupCountThisSession)")
                Spacer()
                Text("Total \(context.state.totalPickupCount)")
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.white.opacity(0.7))
        }
        .padding(18)
    }
}
