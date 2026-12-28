import SwiftUI
import SpeechLogic

struct NotesListView: View {
    @EnvironmentObject private var notes: NotesStore
    @EnvironmentObject private var player: SpeechPlayer
    @Environment(\.isEInk) private var isEInk
    @ObservedObject private var notebooks = NotebooksStore.shared
    @State private var path: [UUID] = []
    @State private var showingImporter = false
    @State private var importErrorMessage: String?
    @State private var searchText = ""
    @State private var sort: SortOrder = SortOrder.stored
    /// Note whose text the share sheet is presenting (leading swipe → Share).
    @State private var sharingNote: Note?
    /// Note being renamed from the row context menu, and its draft name.
    @State private var renamingNote: Note?
    @State private var renameDraft = ""
    @State private var showingRecycleBin = false
    @State private var showingNotebookManager = false
    /// Set by the "notes are locked" empty state so the user lands directly
    /// on the passphrase field instead of hunting through Settings.
    @State private var showingEncryptionSettings = false
    /// Web-article fetch in flight — one at a time, so a double-tapped
    /// clipboard import can't land the same article twice.
    @State private var isFetchingArticle = false
    @State private var showingWebAddressPrompt = false
    @State private var webAddressField = ""

    /// Which notebook the list is scoped to. Persisted as a string
    /// ("all" / "unfiled" / "nb-<uuid>") so relaunching restores the view.
    private enum Scope: Hashable {
        case all, unfiled, notebook(UUID)
    }

    @AppStorage("activeNotebookScope") private var activeScopeRaw = "all"

    /// Memoized filtered + sectioned list. `SpeechPlayer` is a root
    /// environment object, so every playback progress tick (~3.3 Hz during
    /// speech) and every rate-slider tick (~30×/drag) re-evaluates this
    /// view's body. The old code re-filtered, re-sorted and re-sectioned the
    /// WHOLE library on each of those invocations — the main-thread cost the
    /// user felt as stutter while listening. The memo now recomputes only
    /// when a real input (notes, scope, search, sort) changes; a player tick
    /// alone leaves it identical.
    @State private var memoizedSections: [(title: String?, notes: [Note])] = []
    @State private var memoKey: String = ""

    /// The inputs the sectioned list actually depends on. A player publish is
    /// deliberately NOT one of them.
    private var sectionsKey: String {
        "\(notes.version)|\(activeScopeRaw)|\(searchText)|\(sort.rawValue)"
    }

    private var scope: Scope {
        if activeScopeRaw == "unfiled" { return .unfiled }
        if activeScopeRaw.hasPrefix("nb-"),
           let id = UUID(uuidString: String(activeScopeRaw.dropFirst(3))) {
            return .notebook(id)
        }
        return .all
    }

    private func select(_ newScope: Scope) {
        switch newScope {
        case .all: activeScopeRaw = "all"
        case .unfiled: activeScopeRaw = "unfiled"
        case .notebook(let id): activeScopeRaw = "nb-\(id.uuidString)"
        }
    }

    enum SortOrder: String, CaseIterable, Identifiable {
        case edited, created, title

        var id: String { rawValue }

        var label: String {
            switch self {
            case .edited: return "Last edited"
            case .created: return "Date created"
            case .title: return "Title"
            }
        }

        var icon: String {
            switch self {
            case .edited: return "pencil.and.list.clipboard"
            case .created: return "calendar"
            case .title: return "textformat.abc"
            }
        }

        /// Persisted preference, defaulting to last-edited.
        static var stored: SortOrder {
            UserDefaults.standard.string(forKey: "notesSortOrder").flatMap(SortOrder.init(rawValue:)) ?? .edited
        }

        func persist() {
            UserDefaults.standard.set(rawValue, forKey: "notesSortOrder")
        }
    }

    private var visibleNotes: [Note] {
        var list = notes.notes
        // Notebook scope first (v1.4 grouping).
        switch scope {
        case .all: break
        case .unfiled: list = list.filter { $0.notebookId == nil }
        case .notebook(let id): list = list.filter { $0.notebookId == id }
        }
        if !searchText.isEmpty {
            let needle = searchText.lowercased()
            list = list.filter {
                $0.title.lowercased().contains(needle) || $0.text.lowercased().contains(needle)
            }
        }
        switch sort {
        case .edited: list.sort { $0.updatedAt > $1.updatedAt }
        case .created: list.sort { $0.createdAt > $1.createdAt }
        case .title: list.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }
        return list
    }

    /// Date-era sections (Today / Yesterday / …) when sorted by edit date —
    /// a single anonymous section otherwise. Pinned notes (v1.4) float to
    /// their own "Pinned" section on top.
    ///
    /// This is the pure derivation. The body renders `memoizedSections`,
    /// refreshed from here only when `sectionsKey` changes (see the
    /// onChange hooks in `body`). Separating compute from render is what
    /// makes a playback progress tick a no-op for the list.
    private var sectionedNotes: [(title: String?, notes: [Note])] {
        var sections: [(title: String?, notes: [Note])] = []
        let pinned = visibleNotes.filter { $0.isPinned }
        let rest = visibleNotes.filter { !$0.isPinned }
        if !pinned.isEmpty { sections.append(("Pinned", pinned)) }
        if sort == .edited {
            var order: [String] = []
            var groups: [String: [Note]] = [:]
            for note in rest {
                let key = era(for: note.updatedAt)
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(note)
            }
            sections.append(contentsOf: order.map { ($0, groups[$0]!) })
        } else if !rest.isEmpty {
            sections.append((nil, rest))
        }
        return sections
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                // A sealed library with no key in memory must NOT read as
                // an empty one: the notes are on the device, just unreadable.
                // This check comes first — `notes.notes.isEmpty` is true in
                // this state too.
                if notes.isLocked {
                    lockedState
                } else if notes.notes.isEmpty {
                    emptyState
                } else if memoizedSections.allSatisfy({ $0.notes.isEmpty }) && !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else if memoizedSections.allSatisfy({ $0.notes.isEmpty }) {
                    scopeEmptyState
                } else {
                    notesList
                }
            }
            .navigationTitle("Speechnotes")
            .navigationDestination(for: UUID.self) { id in
                NoteEditorView(noteId: id)
            }
            .navigationDestination(isPresented: $showingRecycleBin) {
                RecycleBinView()
            }
            .navigationDestination(isPresented: $showingEncryptionSettings) {
                EncryptionSettingsView()
                    .environmentObject(notes)
            }
            .searchable(text: $searchText, prompt: "Search notes")
            .onChange(of: sort) { newValue in
                newValue.persist()
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    sortAndImportMenu
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        let note = notes.createNote(notebookId: scopeNotebookId)
                        path.append(note.id)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New note")
                }
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: ImportService.acceptedContentTypes,
                allowsMultipleSelection: false
            ) { result in
                Task { @MainActor in
                    switch result {
                    case .success(let urls):
                        if let url = urls.first { importFile(at: url) }
                    case .failure(let error):
                        importErrorMessage = error.localizedDescription
                    }
                }
            }
            .onOpenURL { url in
                handleOpenURL(url)
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first else { return false }
                // A dragged http(s) link is a web article, not a file — this
                // used to hit the file importer's "Unsupported file type".
                if url.isFileURL {
                    importFile(at: url)
                } else {
                    importWebArticle(url)
                }
                return true
            }
            .dropDestination(for: String.self) { strings, _ in
                guard let text = strings.first?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !text.isEmpty else { return false }
                addNote(text: text)
                return true
            }
            .sheet(isPresented: shareSheetBinding) {
                if let url = player.shareURL {
                    ShareSheet(items: [url])
                }
            }
            .sheet(isPresented: $showingNotebookManager) {
                NotebookListView(notebooks: notebooks, notes: notes)
            }
            .alert(
                "Import failed",
                isPresented: Binding(
                    get: { importErrorMessage != nil },
                    set: { if !$0 { importErrorMessage = nil } }
                )
            ) {
                Button("OK") { importErrorMessage = nil }
            } message: {
                Text(importErrorMessage ?? "")
            }
            .alert(
                "Import from Web Address",
                isPresented: $showingWebAddressPrompt
            ) {
                TextField("https://…", text: $webAddressField)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Import") {
                    if let url = WebArticle.url(in: webAddressField) {
                        importWebArticle(url)
                    } else {
                        importErrorMessage = "That doesn't look like a web address."
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Paste a link — the article's text is fetched and saved as a note.")
            }
            .alert(
                "Rename note",
                isPresented: Binding(
                    get: { renamingNote != nil },
                    set: { if !$0 { renamingNote = nil } }
                )
            ) {
                TextField("Title", text: $renameDraft)
                Button("Rename") {
                    if let note = renamingNote {
                        renameNote(note, to: renameDraft)
                    }
                    renamingNote = nil
                }
                Button("Cancel", role: .cancel) { renamingNote = nil }
            }
        }
        .sheet(item: $sharingNote) { note in
            ShareSheet(items: [note.text])
        }
        // Refresh the sectioned-list memo when one of its REAL inputs
        // changes. Engines of note: notes.version (any store mutation),
        // scope, search text, sort. Deliberately absent: every SpeechPlayer
        // publish — the player is a root environment object, so progress
        // ticks and slider drags re-enter this body ~3×/s and 30×/drag, and
        // the old inline derivation re-filtered + re-sorted + re-sectioned
        // the whole library on each of those (the mid-listen stutter).
        .onChange(of: sectionsKey) { _ in
            memoizedSections = sectionedNotes
        }
        .onAppear {
            if memoKey != sectionsKey {
                memoKey = sectionsKey
                memoizedSections = sectionedNotes
            }
        }
        // Exports triggered from the list's swipe actions have no editor
        // alert to surface failures — the toast does it here.
        .onChange(of: player.exportState) { state in
            if case .failed(let message) = state {
                ToastCenter.shared.show("Export failed — \(message)")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .miniPlayerJumpToNote)) { _ in
            jumpToPlayingNote()
        }
        .onReceive(NotificationCenter.default.publisher(for: .widgetNewNote)) { _ in
            // The New note widget: the same path the toolbar's plus button
            // runs — a note in the current notebook scope, opened.
            let note = notes.createNote(notebookId: scopeNotebookId)
            path.append(note.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .widgetOpenNote)) { notification in
            // A recents row: push that note — only if it still exists.
            guard let id = notification.object as? UUID,
                  notes.notes.contains(where: { $0.id == id }) else { return }
            path.append(id)
        }
    }

    // MARK: - List

    /// Notebook chips (Joplin-style scoping): All / notebooks / Unfiled,
    /// plus the manage entry. Rendered as the list's first section.
    private var notebookChipRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                scopeChip(title: "All notes", count: notes.notes.count, isActive: scope == .all) {
                    select(.all)
                }
                ForEach(notebooks.notebooks) { notebook in
                    scopeChip(
                        title: notebook.name,
                        count: notes.notes(inNotebook: notebook.id).count,
                        isActive: scope == .notebook(notebook.id)
                    ) {
                        select(.notebook(notebook.id))
                    }
                }
                scopeChip(
                    title: "Unfiled",
                    count: notes.notes(inNotebook: nil).count,
                    isActive: scope == .unfiled
                ) {
                    select(.unfiled)
                }
                Button {
                    Haptics.tap()
                    showingNotebookManager = true
                } label: {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background {
                            // E-Ink: square chip, paper fill, ink hairline.
                            if isEInk {
                                EInk.surface
                            } else {
                                Capsule().fill(Color.secondary.opacity(0.12))
                            }
                        }
                }
                .accessibilityLabel("Manage notebooks")
            }
            .padding(.horizontal, 4)
        }
    }

    private func scopeChip(title: String, count: Int, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.caption.weight(isActive ? .semibold : .regular))
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isActive ? Color.white.opacity(isEInk ? 1 : 0.8) : Color.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background {
                // E-Ink: square chips — the active one is a solid ink block
                // (white text), inactive ones are paper with an ink hairline.
                // Meaning comes from weight and border, not hue.
                if isEInk {
                    Rectangle()
                        .fill(isActive ? Color.black : Color.white)
                        .overlay(
                            Rectangle().strokeBorder(
                                isActive ? Color.clear : Color.black,
                                lineWidth: 1
                            )
                        )
                } else {
                    Capsule().fill(isActive ? Color.accentColor : Color.secondary.opacity(0.12))
                }
            }
            .foregroundStyle(isActive ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private var notesList: some View {
        List {
            Section {
                notebookChipRow
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 2, trailing: 12))
                    .listRowBackground(Color.clear)
            }

            ForEach(memoizedSections, id: \.title) { section in
                Section {
                    ForEach(section.notes) { note in
                        NavigationLink(value: note.id) {
                            NoteRowView(note: note, meta: notes.metadata(for: note))
                        }
                        .contextMenu {
                            Button {
                                notes.setPinned(!note.isPinned, noteId: note.id)
                            } label: {
                                Label(note.isPinned ? "Unpin" : "Pin", systemImage: note.isPinned ? "pin.slash" : "pin")
                            }
                            Button {
                                notes.setFavorite(!note.isFavorite, noteId: note.id)
                            } label: {
                                Label(note.isFavorite ? "Unfavorite" : "Favorite", systemImage: note.isFavorite ? "star.slash" : "star")
                            }
                            Button {
                                renameDraft = note.title
                                renamingNote = note
                            } label: {
                                Label("Rename…", systemImage: "pencil")
                            }
                            Button {
                                sharingNote = note
                            } label: {
                                Label("Share", systemImage: "doc.on.doc")
                            }
                            Button {
                                exportNote(note)
                            } label: {
                                Label("Export", systemImage: "square.and.arrow.up")
                            }
                            Button {
                                sendToBookDrop(note)
                            } label: {
                                Label("Send with BookDrop", systemImage: "wifi")
                            }
                            Menu {
                                Button("Unfiled") {
                                    notes.move(noteId: note.id, to: nil)
                                }
                                ForEach(notebooks.notebooks) { notebook in
                                    Button(notebook.name) {
                                        notes.move(noteId: note.id, to: notebook.id)
                                    }
                                }
                            } label: {
                                Label("Move to notebook", systemImage: "folder")
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                let deletedTitle = note.title
                                notes.delete(noteId: note.id)
                                // The bin already makes this recoverable; the
                                // toast just puts recovery one tap away.
                                ToastCenter.shared.show(
                                    "Deleted \"\(deletedTitle.prefix(32))\"",
                                    actionTitle: "Undo"
                                ) {
                                    notes.recover(noteId: note.id)
                                }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            Button {
                                notes.setPinned(!note.isPinned, noteId: note.id)
                            } label: {
                                Label(note.isPinned ? "Unpin" : "Pin", systemImage: note.isPinned ? "pin.slash" : "pin")
                            }
                            // E-Ink: ink blocks — identity comes from the
                            // glyph, not the hue.
                            .tint(isEInk ? Color.black : .orange)
                            Button {
                                sharingNote = note
                            } label: {
                                Label("Share", systemImage: "doc.on.doc")
                            }
                            .tint(isEInk ? Color.black : .indigo)
                            Button {
                                exportNote(note)
                            } label: {
                                Label("Export", systemImage: "square.and.arrow.up")
                            }
                            .tint(isEInk ? Color.black : .blue)
                        }
                    }
                    // Offsets index this section's slice, not the store —
                    // resolve to ids before deleting.
                    .onDelete { offsets in
                        for index in offsets {
                            notes.delete(noteId: section.notes[index].id)
                        }
                    }
                } header: {
                    if let title = section.title {
                        Text(title)
                    }
                }
            }
        }
        // E-Ink: flat full-width rows with hairline separators on paper,
        // instead of the rounded inset cards. No-op outside E-Ink.
        .einkListStyle()
    }

    private func era(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: Date()).day ?? .max
        if days < 7 { return "Previous 7 days" }
        return "Older"
    }

    /// Notebook id for the active scope — nil for All/Unfiled.
    private var scopeNotebookId: UUID? {
        if case .notebook(let id) = scope { return id }
        return nil
    }

    private var scopeEmptyState: some View {
        ContentUnavailableView {
            Label(
                scope == .unfiled ? "No unfiled notes" : "No notes in this notebook",
                systemImage: "tray"
            )
        } description: {
            Text("New notes created here land in this scope.")
        } actions: {
            Button {
                let note = notes.createNote(notebookId: scopeNotebookId)
                path.append(note.id)
            } label: {
                Label("New note", systemImage: "square.and.pencil")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    /// The notes file is encrypted and the vault has no key in memory.
    /// Reading this as "no notes" would be a lie and a data-loss report
    /// waiting to happen, so the screen says exactly what happened and
    /// points at the one place the passphrase can be entered.
    private var lockedState: some View {
        ContentUnavailableView {
            Label("Notes are locked", systemImage: "lock.fill")
        } description: {
            Text("Your notes are on this device, encrypted. Enter your passphrase in Settings → Encryption to read them.")
        } actions: {
            Button {
                showingEncryptionSettings = true
            } label: {
                Label("Open encryption settings", systemImage: "key")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No notes yet", systemImage: "waveform")
        } description: {
            Text("Write something and hear it read aloud — fully offline.")
        } actions: {
            HStack(spacing: 12) {
                Button {
                    let note = notes.createNote(notebookId: scopeNotebookId)
                    path.append(note.id)
                } label: {
                    Label("New note", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    showingImporter = true
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var sortAndImportMenu: some View {
        Menu {
            Picker("Sort by", selection: $sort) {
                ForEach(SortOrder.allCases) { order in
                    Label(order.label, systemImage: order.icon).tag(order)
                }
            }
            Divider()
            Button {
                showingImporter = true
            } label: {
                Label("Import from Files…", systemImage: "folder")
            }
            // The always-works web channel: no share extension is possible
            // in LiveContainer, so a pasted address is the one path that
            // never depends on the host app forwarding anything.
            Button {
                webAddressField = ""
                showingWebAddressPrompt = true
            } label: {
                Label("Import from Web Address…", systemImage: "globe")
            }
            Divider()
            Button {
                showingRecycleBin = true
            } label: {
                Label(
                    "Recently Deleted\(!notes.deletedNotes.isEmpty ? " (\(notes.deletedNotes.count))" : "")",
                    systemImage: "trash"
                )
            }
            // hasStrings is a cheap content-free check — reading .string here
            // would hit the (possibly remote) pasteboard on every render and
            // can trigger iOS paste prompts. Content is read on tap instead.
            if UIPasteboard.general.hasStrings {
                Button {
                    importFromClipboard()
                } label: {
                    Label("New note from clipboard", systemImage: "doc.on.clipboard")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    // MARK: - Actions

    private func importFromClipboard() {
        guard let text = ImportService.clipboardText() else { return }
        // A lone link on the pasteboard is a share intent: fetch the
        // article. This is THE paywall/reader workflow — Safari's "Copy"
        // followed by this menu — and it used to save the raw URL string
        // as a note. On fetch failure the link is still saved, so nothing
        // is lost either way.
        if let url = WebArticle.url(in: text) {
            importWebArticle(url)
            return
        }
        addNote(text: text)
    }

    private func exportNote(_ note: Note) {
        Haptics.tap()
        // The file lands in Documents/Exports named for the TITLE — the old
        // "Note-2026-…" told the user nothing two days later.
        player.export(note.text, title: note.title)
    }

    /// Row-menu rename. A blank draft clears the explicit title so the row
    /// falls back to the derived first-sentence title — the same fallback
    /// the editor's title field uses.
    private func renameNote(_ note: Note, to draft: String) {
        var updated = note
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.explicitTitle = trimmed.isEmpty ? nil : String(trimmed.prefix(120))
        notes.update(updated)
        Haptics.success()
    }

    /// Hands the note to the app-level BookDrop send sheet (already ticked)
    /// — the same route Storage's export rows and BackupExport use, so the
    /// user never leaves the list to share over the local network.
    private func sendToBookDrop(_ note: Note) {
        Haptics.tap()
        NotificationCenter.default.post(
            name: .bookDropSendRequest,
            object: BookDropRequest(payload: .note, noteIDs: [note.id])
        )
    }

    private func jumpToPlayingNote() {
        guard let id = player.nowPlayingNoteId,
              notes.notes.contains(where: { $0.id == id }) else { return }
        if path != [id] {        // re-render once; keep the root stable
            path = [id]
        }
    }

    private var shareSheetBinding: Binding<Bool> {
        Binding(
            get: { player.shareURL != nil },
            set: { if !$0 { player.shareURL = nil } }
        )
    }

    // MARK: - Import

    /// Fetches a web article and lands its reader text as a note. Every
    /// share channel funnels here: clipboard link, drag & drop, the
    /// speechnotes://?url= scheme, raw https:// open-URLs and the
    /// "Import from Web Address…" prompt. The link itself becomes the note
    /// last — a share is never silently dropped.
    private func importWebArticle(_ url: URL) {
        guard !isFetchingArticle else {
            ToastCenter.shared.show("Already fetching an article…")
            return
        }
        isFetchingArticle = true
        ToastCenter.shared.show("Fetching \(url.host ?? "article")…", duration: 8)
        Task.detached(priority: .userInitiated) {
            // Bounded awaits all the way down (fetch timeout, settle caps,
            // the extraction-JS claim race), so this Task always completes
            // and `isFetchingArticle` always resets — a backgrounded
            // import can no longer wedge the importer with a hung
            // "Already fetching an article…" state.
            //
            // There is NO legacy fallback any more: the old regex
            // tag-stripper saved the page's navigation labels and footer
            // as if they were the article (the "bad format" in the report).
            // A note that says "I could not read this" beats one that
            // pretends.
            let fetched = await WebArticleService.shared.article(from: url)
            await MainActor.run {
                isFetchingArticle = false
                guard let fetched else {
                    Haptics.warning()
                    addNote(text: url.absoluteString)
                    ToastCenter.shared.show(
                        "Couldn't fetch the article — saved the link instead",
                        duration: 4
                    )
                    return
                }
                Haptics.success()
                // The formatted body when the walker produced one —
                // headings, lists, quotes, tables, images and the page's
                // own hyperlinks (textContent flattens those away) — plain
                // textContent otherwise. Speech strips the sigils either
                // way (MarkdownText.plainText).
                var text = fetched.markdown ?? fetched.text
                let title = fetched.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty, !text.hasPrefix(title) {
                    // The article's own headline first, as a PLAIN line —
                    // the note title derives from it like every other
                    // note's does, and a "# " prefix would leak into the
                    // derived title shown in rows and the title field.
                    text = title + "\n\n" + text
                }
                // A page that LOOKED walled: the capture is the public part
                // only, and the note says so instead of letting the reader
                // find out at the paywall. The bypass is gone — there is
                // nothing more to fetch.
                if fetched.paywalled {
                    text += "\n\n> This article looks paywalled — only what was public was captured."
                }
                // A tappable source, and the display renderer speaks it as
                // just "Source" when Render Markdown is on.
                text += "\n\n[Source](\(url.absoluteString))"
                // A first formatted import opts into markdown rendering —
                // headings, links and lists only exist on screen with it
                // on, and showing the note as raw sigils would read as
                // "no formatting" anyway. Only when the setting was never
                // touched (object(forKey:) nil = never set — @AppStorage
                // materializes the key on first write); an explicit off
                // stays off.
                if UserDefaults.standard.object(forKey: "renderMarkdown") == nil {
                    UserDefaults.standard.set(true, forKey: "renderMarkdown")
                }
                addNote(text: text)
                ToastCenter.shared.show(
                    fetched.route == .feed ? "Feed imported" : "Article imported"
                )
            }
        }
    }

    private func importFile(at url: URL) {
        guard ImportService.canImport(url) else {
            importErrorMessage = "Unsupported file type: \(url.lastPathComponent)"
            return
        }
        Task.detached(priority: .userInitiated) {
            let imported = await ImportService.importText(from: url)
            await MainActor.run {
                guard let imported else {
                    Haptics.warning()
                    importErrorMessage = "Could not extract text from \(url.lastPathComponent)."
                    return
                }
                Haptics.success()
                addNote(text: imported.text)
            }
        }
    }

    private func handleOpenURL(_ url: URL) {
        if url.isFileURL {
            importFile(at: url)
            return
        }
        let scheme = url.scheme?.lowercased()
        // A forwarded web article: LiveContainer and Shortcuts hand over the
        // raw https:// URL the user shared from Safari. This used to fall
        // through the speechnotes guard below and vanish.
        if scheme == "http" || scheme == "https" {
            importWebArticle(url)
            return
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              scheme == "speechnotes" else { return }
        let queryItems = components.queryItems ?? []
        // speechnotes://import?url=… — the Shortcuts/automation form of the
        // share (validated + scheme-less forms normalized by WebArticle).
        if let target = queryItems.first(where: { $0.name == "url" })?.value
            .flatMap({ WebArticle.url(in: $0) }) {
            importWebArticle(target)
            return
        }
        guard let text = queryItems.first(where: { $0.name == "text" })?.value,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            Log.shared.error("NotesList: speechnotes:// URL without usable text")
            return
        }
        addNote(text: text)
    }

    /// Shared websites and raw open-URLs use the same title-preserving
    /// article importer as the clipboard and web-address prompt.
    private func importWebsite(_ url: URL) {
        importWebArticle(url)
    }

    /// Imported text lands verbatim; the note's title derives from its first
    /// line like every other note.
    private func addNote(text: String) {
        // Cleaning here covers every text that reaches the store — the Files
        // importer, the clipboard entry, drop targets and the speechnotes://
        // URL — because they all funnel through this one call. ImportService
        // already cleans file reads; this is the second, idempotent pass that
        // catches the paths that never touch a file.
        //
        // DISPLAY-SAFE (2026-10-08): the note body is content, not speech
        // text. The old pass (`SpeechText.forText`) stripped emoji — number
        // keycaps, color circles, skin-tone variants — out of every note
        // created from a paste or drop, which is exactly the "emojis not
        // showing" report. Control bytes and zero-width junk still go; the
        // speech path derives its own emoji-free text at play time.
        let cleaned = SpeechSanitizer.displaySafe(text)
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            Haptics.warning()
            importErrorMessage = "That text has nothing to read aloud."
            return
        }
        let note = notes.createNote(notebookId: scopeNotebookId)
        var updated = note
        updated.text = cleaned
        notes.update(updated)
        path.append(note.id)
    }
}
