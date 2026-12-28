import Foundation

/// The deep links the app acts on. This router sits at the root scene
/// (SpeechnotesApp) and serves the WIDGETS first: installed through
/// SideStore, whose free-account provisioning strips the App Group a
/// shared container would need, the widgets carry no shared data and
/// speak through this scheme alone.
///
/// Widget grammar (every link opens the app in the foreground):
///   speechnotes://resume                       — replay the most recent bookmark
///   speechnotes://new                          — a new note on the Notes tab
///   speechnotes://player?cmd=toggle|back|forward|stop
///   speechnotes://open?book=<uuid> | ?note=<uuid>  — a recents row
///
/// Import traffic (file URLs, https pages, `speechnotes://import?url=…`
/// and `?text=…`) is NOT handled here: NotesListView's own `.onOpenURL`
/// has owned it since v1.6, and every registered handler receives every
/// URL — so this router ignores anything it does not name, and the
/// import paths keep their single owner.
/// MainActor: everything it touches (the player, notifications) lives on
/// the main actor, and `.onOpenURL` runs there.
@MainActor
enum DeepLink {
    static func handle(_ url: URL, player: SpeechPlayer) {
        guard url.scheme?.lowercased() == "speechnotes" else { return }
        switch url.host?.lowercased() {
        case "resume":
            if player.state == .idle {
                player.resumeMostRecentBookmark()
            } else {
                // Already sounding — Resume means "show me the player".
                // The tab switch and the reader push live on the
                // notification listeners.
                NotificationCenter.default.post(
                    name: player.nowPlayingBookId == nil
                        ? .miniPlayerJumpToNote : .miniPlayerJumpToBook,
                    object: nil)
            }
        case "new":
            NotificationCenter.default.post(name: .widgetNewNote, object: nil)
        case "open":
            // A recents row: open THAT item. Books ride the same jump the
            // mini-player uses; notes get their own push.
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let book = query.first(where: { $0.name == "book" })?.value {
                NotificationCenter.default.post(name: .miniPlayerJumpToBook, object: book)
            } else if let note = query.first(where: { $0.name == "note" })?.value.flatMap(UUID.init(uuidString:)) {
                NotificationCenter.default.post(name: .widgetOpenNote, object: note)
            }
        case "player":
            if let cmd = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "cmd" })?.value {
                player.widgetTransport(cmd.lowercased())
            }
            // Stop needs no surface; anything else lands on what is sounding.
            if player.state != .idle {
                NotificationCenter.default.post(
                    name: player.nowPlayingBookId == nil
                        ? .miniPlayerJumpToNote : .miniPlayerJumpToBook,
                    object: nil)
            }
        default:
            break
        }
    }
}

extension Notification.Name {
    /// The New note widget tapped: NotesListView creates and opens a note.
    static let widgetNewNote = Notification.Name("Widget.newNote")
    /// A recents row tapped: NotesListView pushes that note.
    static let widgetOpenNote = Notification.Name("Widget.openNote")
}
