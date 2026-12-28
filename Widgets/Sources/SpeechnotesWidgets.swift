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

// MARK: - The brand surface

/// The app's own accent (the compiled asset), pinned here because the
/// widget target ships no asset catalog.
private let accent = Color(red: 0.102, green: 0.737, blue: 0.612)

/// The tiles share one identity: a deep teal wash (the accent, darkened
/// and cooled) with the action floating on frosted glass and a quiet
/// waveform running along the bottom — the app reads as "audio" before
/// its label is read.
private let tileGradient = LinearGradient(
    colors: [
        Color(red: 0.016, green: 0.196, blue: 0.196),
        Color(red: 0.043, green: 0.310, blue: 0.278),
        accent.opacity(0.88),
    ],
    startPoint: .topLeading,
    endPoint: .bottomTrailing
)

/// A few thin bars, the heights of a spoken phrase — decoration that
/// names the app's business without a word.
private struct Waveform: View {
    var bright: Double = 0.55

    var body: some View {
        HStack(spacing: 3) {
            ForEach([10.0, 18.0, 26.0, 14.0, 22.0, 8.0], id: \.self) { height in
                Capsule()
                    .fill(Color.white.opacity(bright))
                    .frame(width: 3, height: height)
            }
        }
    }
}

/// The frosted disc the primary action sits in.
private struct GlassDisc<Content: View>: View {
    var diameter: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        content
            .font(.system(size: diameter * 0.44, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(Color.white.opacity(0.18)))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
    }
}

// MARK: - Shared plumbing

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

// MARK: - Resume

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

private struct ResumeEntryView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                Image(systemName: "play.fill")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(accent)
                    .widgetBackground()
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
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
                .widgetBackground()
            default:
                VStack(alignment: .leading, spacing: 0) {
                    Spacer()
                    GlassDisc(diameter: 64) {
                        Image(systemName: "play.fill")
                    }
                    Spacer()
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Resume")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("Continue listening")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
                    Waveform(bright: 0.4)
                }
                .padding(14)
                .widgetBackground(tileGradient)
            }
        }
        // One whole-tile target — a small widget and the lock-screen
        // accessories carry exactly one.
        .widgetURL(deepLink("resume"))
    }
}

// MARK: - New note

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

private struct NewNoteEntryView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(accent)
                    .widgetBackground()
            default:
                VStack(alignment: .leading, spacing: 0) {
                    Spacer()
                    GlassDisc(diameter: 64) {
                        Image(systemName: "square.and.pencil")
                    }
                    Spacer()
                    VStack(alignment: .leading, spacing: 1) {
                        Text("New note")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("Capture a thought")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
                    Waveform(bright: 0.4)
                }
                .padding(14)
                .widgetBackground(tileGradient)
            }
        }
        .widgetURL(deepLink("new"))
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
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Waveform(bright: 0.75)
                Spacer(minLength: 0)
                Text("Playback")
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Speechnotes")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
            }
            Spacer(minLength: 6)
            // Four Links, four targets — a medium widget may carry more
            // than one.
            ControlDisc(symbol: "backward.end.fill", cmd: "back",
                        accessibility: "Previous")
            ControlDisc(symbol: "playpause.fill", cmd: "toggle",
                        accessibility: "Play or pause", prominent: true)
            ControlDisc(symbol: "forward.end.fill", cmd: "forward",
                        accessibility: "Next")
            ControlDisc(symbol: "stop.fill", cmd: "stop",
                        accessibility: "Stop")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .widgetBackground(tileGradient)
    }
}

/// A transport button: frosted on the tile, or inverted — a white disc
/// with the teal glyph — for the primary play/pause.
private struct ControlDisc: View {
    let symbol: String
    let cmd: String
    let accessibility: String
    var prominent = false

    var body: some View {
        Link(destination: deepLink("player", cmd: cmd)) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 22 : 17, weight: .bold))
                .foregroundStyle(prominent ? AnyShapeStyle(accent) : AnyShapeStyle(Color.white))
                .frame(width: prominent ? 56 : 46, height: prominent ? 56 : 46)
                .background {
                    if prominent {
                        Circle().fill(Color.white)
                    } else {
                        Circle().fill(Color.white.opacity(0.16))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
                    }
                }
        }
        .accessibilityLabel(accessibility)
    }
}

// MARK: - Backgrounds

private extension View {
    /// The system widget container with the given fill; accessories render
    /// over the lock screen's chrome, so they stay clear there.
    func widgetBackground<S: ShapeStyle>(_ style: S) -> some View {
        containerBackground(for: .widget) { style }
    }

    func widgetBackground() -> some View {
        containerBackground(for: .widget) { Color.clear }
    }
}
