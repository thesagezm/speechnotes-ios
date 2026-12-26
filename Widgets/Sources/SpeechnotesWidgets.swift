import WidgetKit
import SwiftUI

/// The Speechnotes widgets: Resume, New note and Quick controls.
///
/// No App Group, and no shared data: SideStore's free-account provisioning
/// strips entitlements, so the widgets read nothing from the app and act
/// purely through `speechnotes://` deep links, which the app's router
/// (App/Sources/DeepLink.swift) handles. Every surface is therefore
/// static — one timeline entry, never refreshed — and every tap opens the
/// app in the foreground. Content that would need live state ("the book
/// you paused at 12:40") is deliberately generic for the same reason.
@main
struct SpeechnotesWidgetsBundle: WidgetBundle {
    var body: some Widget {
        ResumeWidget()
        NewNoteWidget()
        QuickControlsWidget()
    }
}

// MARK: - Shared plumbing

/// The app's own accent (the compiled asset), pinned here because the
/// widget target ships no asset catalog.
private let accent = Color(red: 0.102, green: 0.737, blue: 0.612)

private struct Entry: TimelineEntry {
    let date: Date
}

/// One entry, policy `.never`: the content never goes stale, so the
/// system never needs to reload the widget.
private struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: .now))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: .now)], policy: .never))
    }
}

/// `speechnotes://resume`, `speechnotes://new` and
/// `speechnotes://player?cmd=…` — the grammar DeepLink.swift names.
private func deepLink(_ host: String, cmd: String? = nil) -> URL {
    var components = URLComponents()
    components.scheme = "speechnotes"
    components.host = host
    if let cmd { components.queryItems = [URLQueryItem(name: "cmd", value: cmd)] }
    return components.url!
}

/// The standard widget chrome, the way WidgetKit wants it since iOS 17:
/// clear over the system's own container, so tinted and StandBy home
/// screens restyle the tile themselves. Accessories render over the lock
/// screen's chrome, so they stay clear too.
private extension View {
    func widgetChrome() -> some View {
        containerBackground(for: .widget) { Color.clear }
    }
}

/// A big, obviously-tappable action: symbol over a one-word label.
private struct ActionTile: View {
    let symbol: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(accent)
                .frame(height: 44)
            VStack(spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

/// The Resume look per family: the tile reads "keep going", the lock
/// screen reads a play control.
private struct ResumeEntryView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(accent)
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(accent)
                        Text("Resume")
                            .font(.headline)
                    }
                    Text("Pick up where you left off")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            default:
                ActionTile(symbol: "play.circle.fill", title: "Resume",
                           subtitle: "Continue listening")
            }
        }
        // One whole-tile target — a small widget and the lock-screen
        // accessories carry exactly one.
        .widgetURL(deepLink("resume"))
        .widgetChrome()
    }
}

struct ResumeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Speechnotes.Resume", provider: Provider()) { _ in
            ResumeEntryView()
        }
        .configurationDisplayName("Resume")
        .description("Jump back into the note or book you were listening to.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular])
    }
}

// MARK: - New note

private struct NewNoteEntryView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 26))
                    .foregroundStyle(accent)
            default:
                ActionTile(symbol: "square.and.pencil", title: "New note",
                           subtitle: "Capture a thought")
            }
        }
        .widgetURL(deepLink("new"))
        .widgetChrome()
    }
}

struct NewNoteWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Speechnotes.NewNote", provider: Provider()) { _ in
            NewNoteEntryView()
        }
        .configurationDisplayName("New note")
        .description("Start a new note, straight from the Home Screen.")
        .supportedFamilies([.systemSmall, .accessoryCircular])
    }
}

// MARK: - Quick controls

/// Transport for whatever is sounding — a book skips whole chapters, a
/// note steps sentence by sentence, matching the lock-screen remote.
struct QuickControlsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Speechnotes.QuickControls", provider: Provider()) { _ in
            QuickControlsEntryView()
        }
        .configurationDisplayName("Quick controls")
        .description("Play, pause, skip and stop right from the Home Screen.")
        .supportedFamilies([.systemMedium])
    }
}

private struct QuickControlsEntryView: View {
    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: "waveform")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(accent)
                Text("Playback")
                    .font(.headline)
                Text("Speechnotes")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            // Four Links, four targets — a medium widget may carry more
            // than one.
            ControlButton(symbol: "backward.end.fill", cmd: "back")
            ControlButton(symbol: "playpause.fill", cmd: "toggle", prominent: true)
            ControlButton(symbol: "forward.end.fill", cmd: "forward")
            ControlButton(symbol: "stop.fill", cmd: "stop")
        }
        .padding(.horizontal, 4)
        .widgetChrome()
    }
}

private struct ControlButton: View {
    let symbol: String
    let cmd: String
    var prominent = false

    var body: some View {
        Link(destination: deepLink("player", cmd: cmd)) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 24 : 20, weight: .semibold))
                .foregroundStyle(prominent ? Color.white : accent)
                .frame(width: prominent ? 54 : 46, height: prominent ? 54 : 46)
                .background {
                    Circle().fill(prominent ? accent : accent.opacity(0.14))
                }
        }
        .accessibilityLabel(cmd == "back" ? "Previous"
            : cmd == "forward" ? "Next"
            : cmd == "stop" ? "Stop" : "Play or pause")
    }
}
