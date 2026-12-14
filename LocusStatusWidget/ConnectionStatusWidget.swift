import ActivityKit
import SwiftUI
import WidgetKit

@main
struct ConnectionStatusWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ConnectionActivityAttributes.self) { context in
            let status = Presentation(context)
            HStack(spacing: 12) {
                status.icon
                    .font(.title2)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Locus")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(status.title)
                        .font(.headline)
                }
                Spacer(minLength: 0)
            }
            .padding()
            .accessibilityElement(children: .combine)
            .widgetURL(URL(string: "locus://status"))
        } dynamicIsland: { context in
            let status = Presentation(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { status.icon }
                DynamicIslandExpandedRegion(.trailing) { Text("Locus") }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(status.title).font(.headline)
                }
            } compactLeading: {
                Image(systemName: "location.fill")
                    .accessibilityLabel("Locus")
            } compactTrailing: {
                status.icon
            } minimal: {
                status.icon
            }
            .widgetURL(URL(string: "locus://status"))
        }
    }
}

private struct Presentation {
    let title: String
    let symbol: String
    let tint: Color

    init(_ context: ActivityViewContext<ConnectionActivityAttributes>) {
        switch context.state.status {
        case .connected where context.isStale:
            title = "Status unconfirmed"
            symbol = "questionmark.circle.fill"
            tint = .orange
        case .connected:
            title = "Spoofing connected"
            symbol = "checkmark.circle.fill"
            tint = .green
        case .disconnected:
            title = "Connection interrupted"
            symbol = "exclamationmark.circle.fill"
            tint = .orange
        case .stopped:
            title = "Spoofing stopped"
            symbol = "stop.circle.fill"
            tint = .secondary
        }
    }

    var icon: some View {
        Image(systemName: symbol)
            .foregroundStyle(tint)
            .accessibilityLabel(title)
    }
}
