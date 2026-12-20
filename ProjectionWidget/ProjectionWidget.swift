#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
import AppIntents
import UIKit
import SwiftUI
import WidgetKit

@main
struct CarWithinWidgets: WidgetBundle {
    var body: some Widget {
        CarPlayLauncherWidget()
        ProjectionWidget()
        if #available(iOS 18.0, *) {
            StartCarPlayControl()
            StopCarPlayControl()
        }
    }
}

@available(iOS 18.0, *)
private struct StartCarPlayControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "CarWithin.StartLocalCarPlay") {
            ControlWidgetButton(action: CarPlayControlIntent(.start)) {
                Label("Start CarPlay", systemImage: "play.rectangle.fill")
            }
        }
        .displayName("Start CarPlay")
        .description("Start local CarPlay using your current output settings.")
    }
}

@available(iOS 18.0, *)
private struct StopCarPlayControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "CarWithin.StopCarPlay") {
            ControlWidgetButton(action: CarPlayControlIntent(.stop)) {
                Label("Stop CarPlay", systemImage: "stop.fill")
            }
        }
        .displayName("Stop CarPlay")
        .description("End the current CarPlay session.")
    }
}

private struct CarPlayEntry: TimelineEntry {
    let date: Date
    var preview: UIImage? = nil
}

private struct CarPlayTimeline: TimelineProvider {
    func placeholder(in context: Context) -> CarPlayEntry { CarPlayEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (CarPlayEntry) -> Void) {
        completion(placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CarPlayEntry>) -> Void) {
        let now = Date()
        guard let snapshot = ProjectionPreviewStore.read(now: now),
              let image = UIImage(data: snapshot.jpeg) else {
            completion(Timeline(entries: [CarPlayEntry(date: now)], policy: .never))
            return
        }
        let expiry = snapshot.date.addingTimeInterval(ProjectionPreviewStore.lifetime)
        let entry = CarPlayEntry(date: snapshot.date, preview: image)
        completion(Timeline(entries: [entry, CarPlayEntry(date: expiry)], policy: .after(expiry)))
    }
}

private struct CarPlayLauncherWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ProjectionPreviewStore.kind, provider: CarPlayTimeline()) { entry in
            CarPlayLauncherView(entry: entry)
                .widgetURL(ProjectionPreviewStore.launchURL)
        }
        .configurationDisplayName("Local CarPlay")
        .description("Start CarPlay or return to your current session.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private struct CarPlayLauncherView: View {
    @Environment(\.widgetFamily) private var family
    let entry: CarPlayEntry
    private var small: Bool { family == .systemSmall }
    private var large: Bool { family == .systemLarge }

    private var backdrop: some View {
        LinearGradient(colors: [Color(red: 0.055, green: 0.105, blue: 0.19),
                                Color(red: 0.045, green: 0.24, blue: 0.29)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    @ViewBuilder var body: some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(for: .widget) { backdrop }
        } else {
            content.padding(14).background(backdrop)
        }
    }

    @ViewBuilder private var content: some View {
        if let preview = entry.preview {
            VStack(spacing: 6) {
                Image(uiImage: preview)
                    .resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                HStack(spacing: 5) {
                    Text("Preview")
                    Text(entry.date, style: .time).monospacedDigit()
                    Spacer(minLength: 0)
                    if !small { Text("Open CarPlay").fontWeight(.semibold) }
                    Image(systemName: "arrow.up.right")
                }
                .font(.caption2).lineLimit(1).minimumScaleFactor(0.72)
            }
            .privacySensitive()
            .foregroundStyle(.white)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("CarWithin").font(.caption.weight(.semibold)).opacity(0.8)
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption.weight(.medium))
                }
                if large {
                    Spacer(minLength: 0)
                    Image(systemName: "car.fill")
                        .font(.system(size: 76, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(Color.mint)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                HStack(spacing: small ? 7 : 12) {
                    Image(systemName: "play.fill")
                        .font(.system(size: small ? 12 : 16, weight: .bold))
                        .foregroundStyle(Color(red: 0.04, green: 0.14, blue: 0.18))
                        .frame(width: small ? 28 : 40, height: small ? 28 : 40)
                        .background(Color.mint, in: Circle())
                    Text("Start local CarPlay")
                        .font(.system(small ? .subheadline : .title3, design: .rounded, weight: .semibold))
                        .lineLimit(2).minimumScaleFactor(0.72)
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}

struct ProjectionWidget: Widget {
    private func label(_ phase: ProjectionActivity.Phase) -> LocalizedStringKey {
        switch phase {
        case .battery: "Battery status"
        case .connecting: "Connecting"
        case .video: "CarPlay video active"
        case .reconnecting: "Reconnecting"
        }
    }

    @ViewBuilder
    private func batteryDetails(_ context: ActivityViewContext<ProjectionActivity>) -> some View {
        if context.state.showsBattery {
            if context.isStale || context.state.battery.isEmpty {
                Text("Waiting for battery data").font(.caption)
            } else {
                Text(context.state.battery.joined(separator: " · ")).font(.caption)
            }
        }
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ProjectionActivity.self) { context in
            HStack {
                Image(systemName: context.state.phase.symbol)
                VStack(alignment: .leading) {
                    Text(label(context.state.phase)).font(.headline)
                    if context.state.phase != .battery { Text(context.attributes.output).lineLimit(1) }
                    batteryDetails(context)
                }
                Spacer()
                if context.state.phase != .battery {
                    Text(context.attributes.startedAt, style: .timer)
                        .monospacedDigit().multilineTextAlignment(.trailing)
                }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(label(context.state.phase), systemImage: context.state.phase.symbol)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.phase != .battery { Text(context.attributes.output).lineLimit(1) }
                    batteryDetails(context)
                }
            } compactLeading: {
                Image(systemName: context.state.phase.symbol)
            } compactTrailing: {
                if !context.isStale, let battery = context.state.battery.first {
                    Text(battery).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                } else if context.state.showsBattery {
                    Text("Waiting").lineLimit(1).minimumScaleFactor(0.75)
                } else {
                    Text(context.attributes.startedAt, style: .timer)
                        .monospacedDigit().frame(width: 48)
                }
            } minimal: {
                Image(systemName: context.state.phase.symbol)
            }
        }
    }
}
#else
import SwiftUI
import WidgetKit

@main
struct ProjectionWidget: Widget {
    var body: some WidgetConfiguration { EmptyWidgetConfiguration() }
}
#endif
