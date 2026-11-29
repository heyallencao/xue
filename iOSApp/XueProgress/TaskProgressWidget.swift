import ActivityKit
import SwiftUI
import WidgetKit

@main
struct TaskProgressWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TaskProgressAttributes.self) { context in
            HStack(spacing: 14) {
                Image(systemName: context.state.needsAttention ? "exclamationmark.bubble" : "bubble.left.and.text.bubble.right")
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 5) {
                    Text("雪糕").font(.headline)
                    phase(context.state, stale: context.isStale)
                    Text("已完成 \(context.state.completedSteps) 步")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.forward.app").foregroundStyle(.secondary)
            }
            .padding(16)
            .activityBackgroundTint(Color(uiColor: .secondarySystemBackground))
            .widgetURL(context.attributes.conversationURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("雪糕", systemImage: "bubble.left.and.text.bubble.right").font(.headline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(context.state.completedSteps) 步").font(.caption.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        phase(context.state, stale: context.isStale)
                        Spacer()
                        Link("查看对话", destination: context.attributes.conversationURL).font(.caption.weight(.semibold))
                    }.padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: context.state.needsAttention || context.isStale ? "exclamationmark.bubble" : "bubble.left")
                    .foregroundStyle(.blue)
            } compactTrailing: {
                Text("\(context.state.completedSteps)").monospacedDigit()
                    .accessibilityLabel("已完成 \(context.state.completedSteps) 步")
            } minimal: {
                Image(systemName: context.state.needsAttention || context.isStale ? "exclamationmark.bubble" : "bubble.left")
            }
            .widgetURL(context.attributes.conversationURL)
            .keylineTint(.blue)
        }
    }

    private func phase(_ state: TaskProgressAttributes.ContentState, stale: Bool) -> some View {
        Text(stale && state.isRunning ? "进度暂未更新，点此查看对话" : state.phase)
            .font(.subheadline)
            .lineLimit(2)
    }
}
