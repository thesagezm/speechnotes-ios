import WidgetKit
import SwiftUI

/// The Speechnotes widgets: Continue (recents), Resume, New note and
/// Quick controls.
///
/// Data flows one way, through the App Group container: the app writes a
/// small recents JSON at every playback start (App/Sources/Services/
/// WidgetRecents.swift) and the widgets read it here when their timeline
/// is built. SideStore signing keeps App Groups (AltStore's own widget
/// runs on one); if a profile ever strips the entitlement the container
/// URL comes back nil, `loadRecents()` returns empty, and every tile
/// falls back to its static content — nothing breaks, it just stops
/// naming what you were listening to.
///
/// Every tap is a `speechnotes://` deep link the app's router
/// (App/Sources/DeepLink.swift) handles; taps always open the app in the
/// foreground.
@main
struct SpeechnotesWidgetsBundle: WidgetBundle {
    var body: some Widget {
        ContinueWidget()
        ResumeWidget()
        NewNoteWidget()
        QuickControlsWidget()
    }
}

// MARK: - Shared recents

private struct RecentItem: Codable, Equatable {
    var kind: String // "book" | "note"
    var id: String
    var title: String
    var chapterIndex: Int?
    var date: Date
}

private struct RecentSnapshot: Codable {
    var items: [RecentItem] = []
}

private func loadRecents() -> [RecentItem] {
    guard let dir = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: "group.com.speechnotes.ios"),
        let data = try? Data(contentsOf: dir.appendingPathComponent("widget-recents.json"))
    else { return [] }
    return ((try? JSONDecoder().decode(RecentSnapshot.self, from: data))?.items ?? [])
        .sorted { $0.date > $1.date }
}

// MARK: - Timeline

private struct Entry: TimelineEntry {
    let date: Date
    var recents: [RecentItem] = []
}

/// Reads the shared recents when the timeline is built. One entry with
/// policy `.never`: the content changes only when the APP is used, and a
/// used app gives the system plenty of chances to reload the widget.
private struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: .now, recents: loadRecents()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: .now, recents: loadRecents())], policy: .never))
    }
}

/// `speechnotes://resume`, `speechnotes://new`, `speechnotes://open?…`
/// and `speechnotes://player?cmd=…` — the grammar DeepLink.swift names.
private func deepLink(_ host: String, query: [String: String] = [:]) -> URL {
    var components = URLComponents()
    components.scheme = "speechnotes"
    components.host = host
    if !query.isEmpty {
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
    }
    return components.url!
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

private extension View {
    func widgetBackground<S: ShapeStyle>(_ style: S) -> some View {
        // The style-first `containerBackground(_:for:)` overload — the
        // ViewBuilder one only takes Views (the CI archive caught that).
        containerBackground(style, for: .widget)
    }

    func widgetBackground() -> some View {
        containerBackground(Color.clear, for: .widget)
    }
}

// MARK: - Continue (recents)

/// The last-played books and notes, each row opening that item.
struct ContinueWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Speechnotes.Continue", provider: Provider()) { entry in
            ContinueEntryView(entry: entry)
        }
        .configurationDisplayName("Continue")
        .description("Your most recent books and notes — tap one to open it.")
        .supportedFamilies([.systemMedium])
    }
}

private struct ContinueEntryView: View {
    let entry: Entry

    var body: some View {
        Group {
            if entry.recents.isEmpty {
                // No shared data yet (fresh install, or a profile that
                // stripped the App Group): the two static tiles, so the
                // widget never looks broken.
                HStack(spacing: 12) {
                    StaticTile(symbol: "play.fill", title: "Resume", link: deepLink("resume"))
                    StaticTile(symbol: "square.and.pencil", title: "New note", link: deepLink("new"))
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Waveform(bright: 0.75)
                        Text("Continue")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    .padding(.bottom, 10)
                    ForEach(Array(entry.recents.prefix(3).enumerated()), id: \.offset) { index, item in
                        RecentRow(item: item)
                        if index < min(3, entry.recents.count) - 1 {
                            Rectangle()
                                .fill(Color.white.opacity(0.14))
                                .frame(height: 1)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetBackground(tileGradient)
    }
}

private struct StaticTile: View {
    let symbol: String
    let title: String
    let link: URL

    var body: some View {
        Link(destination: link) {
            VStack(spacing: 8) {
                GlassDisc(diameter: 52) {
                    Image(systemName: symbol)
                }
                Text(title)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct RecentRow: View {
    let item: RecentItem

    var body: some View {
        Link(destination: item.kind == "book"
            ? deepLink("open", query: ["book": item.id])
            : deepLink("open", query: ["note": item.id])) {
            HStack(spacing: 10) {
                Image(systemName: item.kind == "book" ? "book.fill" : "doc.text.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.85))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if item.kind == "book", let chapter = item.chapterIndex {
                        Text("Chapter \(chapter + 1)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "play.circle")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.white.opacity(0.55))
            }
            .padding(.vertical, 6)
        }
    }
}

// MARK: - Resume

struct ResumeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Speechnotes.Resume", provider: Provider()) { entry in
            ResumeEntryView(entry: entry)
        }
        .configurationDisplayName("Resume")
        .description("Jump back into the note or book you were listening to.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular])
    }
}

private struct ResumeEntryView: View {
    let entry: Entry
    @Environment(\.widgetFamily) private var family

    private var recent: RecentItem? { entry.recents.first }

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
                    Text(recent.map { $0.title.isEmpty ? "Pick up where you left off" : $0.title }
                        ?? "Pick up where you left off")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .widgetBackground()
            default:
                VStack(alignment: .leading, spacing: 0) {
                    Spacer()
                    GlassDisc(diameter: 60) {
                        Image(systemName: "play.fill")
                    }
                    Spacer()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Resume")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text(recent?.title ?? "Continue listening")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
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
                    GlassDisc(diameter: 60) {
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
        Link(destination: deepLink("player", query: ["cmd": cmd])) {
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
