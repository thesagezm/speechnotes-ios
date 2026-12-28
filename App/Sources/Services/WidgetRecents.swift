import Foundation

/// The "Continue" data the widgets read. The App Group container is the
/// only channel a widget extension has to the app's data (SideStore
/// signing keeps App Groups — AltStore's own widget runs on one); if a
/// provisioning profile ever strips the entitlement, `containerURL` comes
/// back nil and every read falls back to the widget's static content.
/// Written on the main thread only, at playback start — the moment that
/// defines "continue".
enum WidgetRecents {
    static let appGroupId = "group.com.speechnotes.ios"

    struct Item: Codable, Equatable {
        var kind: String // "book" | "note"
        var id: String
        var title: String
        var chapterIndex: Int?
        var date: Date
    }

    struct Snapshot: Codable {
        var items: [Item]
    }

    /// Most recent first, capped — the widgets show the first few.
    static func record(kind: String, id: String, title: String, chapterIndex: Int? = nil) {
        guard !title.isEmpty else { return }
        var items = read().items
        items.removeAll { $0.kind == kind && $0.id == id }
        items.insert(Item(kind: kind, id: id, title: title, chapterIndex: chapterIndex, date: Date()), at: 0)
        write(Snapshot(items: Array(items.prefix(6))))
    }

    static func read() -> Snapshot {
        guard let url = fileURL(),
              let data = try? Data(contentsOf: url) else { return Snapshot(items: []) }
        return (try? JSONDecoder().decode(Snapshot.self, from: data)) ?? Snapshot(items: [])
    }

    private static func fileURL() -> URL? {
        guard let dir = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupId) else { return nil }
        return dir.appendingPathComponent("widget-recents.json")
    }

    private static func write(_ snapshot: Snapshot) {
        guard let url = fileURL(),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
