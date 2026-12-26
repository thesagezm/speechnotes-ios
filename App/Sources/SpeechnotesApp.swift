import SwiftUI
import SpeechLogic

@main
struct SpeechnotesApp: App {
    @StateObject private var notes = NotesStore()
    /// App-level Books store — BookDrop imports must land on the SAME
    /// instance the Books tab displays, so the shelf updates live.
    @StateObject private var books = BooksStore()
    @StateObject private var player = SpeechPlayer()
    /// App-level audiobook playback — owns the AVAudioPlayer for .audio
    /// books so playback survives tab switches (the reader only binds and
    /// renders). Injected below like the other stores.
    @StateObject private var audioBooks = AudioBookPlayer()
    @StateObject private var theme = AppTheme()
    @Environment(\.scenePhase) private var scenePhase
    /// Set when the scene really reaches `.background` and consumed on the
    /// next `.active` — the foreground reconcile's trigger. NOT a
    /// `previous == .background` comparison: iOS can deliver
    /// `.background → .inactive → .active` (return under a system alert or
    /// Face-ID sheet), and a phase comparison would miss the return
    /// entirely. And NOT every `.active`: `.inactive` blips (Control
    /// Centre, an app-switcher peek, a permission dialog) never suspend the
    /// process, and reconciling on them auto-resumed stale bookmarks over
    /// live sessions and hijacked book chains mid-advance.
    @State private var wasBackgrounded = false
    /// Selected tab — the global mini-player jumps here when the user taps
    /// the bar, then the notes list pushes the speaking note.
    @State private var selectedTab: Tab = .notes
    /// Non-nil while the app-level BookDrop send sheet is up. Any screen
    /// posts `.bookDropSendRequest` (a BookDropRequest) to open it prefilled.
    @State private var bookDropRequest: BookDropRequest?

    init() {
        // First thing the process does after the stores come up: install
        // the crash marker and replay the previous launch's verdict. The
        // 2026-10-23 device log cut off mid-generation with live audio I/O
        // — the next one must be able to say which of "crashed" vs
        // "system-killed (jetsam/purge)" that was.
        CrashMarker.installAndReplay()
        // E-Ink mode persists across launches — flatten the system chrome
        // BEFORE the first frame renders, or the stock glass tab bar
        // flashes for a frame on relaunch into the mode. Read the key
        // directly (the same one AppTheme persists) rather than spinning
        // up a throwaway AppTheme instance.
        EInk.applyChrome(enabled: UserDefaults.standard.string(forKey: "appAppearance") == "eink")
    }

    private enum Tab: Hashable, CaseIterable, Identifiable {
        case notes, books, stats, settings

        var id: Self { self }

        var label: String {
            switch self {
            case .notes: return "Notes"
            case .books: return "Books"
            case .stats: return "Stats"
            case .settings: return "Settings"
            }
        }

        var icon: String {
            switch self {
            case .notes: return "note.text"
            case .books: return "books.vertical"
            case .stats: return "chart.bar.xaxis"
            case .settings: return "gearshape"
            }
        }
    }

    /// Onboarding gate — true after the first-run flow finishes or is skipped.
    @AppStorage("hasOnboarded") private var hasOnboarded = false

    /// The bottom TabView with labels — in BOTH orientations, by request.
    private var tabContent: some View {
        TabView(selection: $selectedTab) {
            NotesListView()
                .tag(Tab.notes)
                .tabItem { Label("Notes", systemImage: "note.text") }
            BooksView()
                .tag(Tab.books)
                .tabItem { Label("Books", systemImage: "books.vertical") }
            StatsTabView()
                .tag(Tab.stats)
                .tabItem { Label("Stats", systemImage: "chart.bar.xaxis") }
            SettingsTabView()
                .tag(Tab.settings)
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }

    var body: some Scene {
        WindowGroup {
            // Bottom tab bar in both orientations (the lateral tab rail was
            // removed by request). The playback controls stay lateral — that
            // distinction is deliberate.
            tabContent
                // E-Ink mode root sweep — nil every SwiftUI transaction's
                // animation and grayscale the whole tree. Plain-Bool
                // modifier because this sits ABOVE the environmentObject
                // injection below (see the .globalMiniPlayer note for why
                // order matters on this chain).
                .modifier(EInkRootModifier(isEInk: theme.isEInk))
                .accentColor(theme.accentColor)
                .preferredColorScheme(theme.colorScheme)
                // Eager StateObject work (engine session setup,
                // NowPlayingCenter) must NOT run during App.init or inside
                // the first render transaction — HANDOVER: this is what
                // crashed the app on launch in LiveContainer. Defer it
                // past the first committed frame.
                .onAppear {
                    let notes = self.notes
                    let books = self.books
                    player.notesProvider = { [notes] id in
                        notes.notes.first(where: { $0.id == id })
                    }
                    BookPlaybackController.shared.bind(to: player)
                    // Foreground reconcile: a book bookmark left behind by a
                    // suspended background session. The store must be in
                    // scope here — SpeechPlayer deliberately knows nothing
                    // about BooksStore.
                    player.bookResumeHandler = { [weak books] bookId, chapterIndex in
                        guard let book = books?.books.first(where: { $0.id.uuidString == bookId }) else {
                            Log.shared.info("SpeechPlayer: book bookmark for a book that is no longer in the library — dropping")
                            return
                        }
                        Task { @MainActor in
                            await BookPlaybackController.shared.resumeBook(book: book, from: chapterIndex)
                        }
                    }
                    // Listening-time recording derives from the players'
                    // published state — zero hooks inside the engines.
                    StatsCenter.shared.attach(player: player, audioBooks: audioBooks)
                    // Single playback ownership (TTS ↔ audiobook): the
                    // moment either surface starts producing audio — a fresh
                    // play, a resume, an audition — it stops the other
                    // through its own position-preserving path, so the two
                    // can never sound together and the item that yields
                    // keeps its bookmark/position resumable. This wiring is
                    // also what re-routes remote commands after a takeover:
                    // the audiobook's stop() clears its activeBookID, so
                    // lock-screen taps fall through to the live owner
                    // instead of being swallowed by a stale handler.
                    player.takesOverOtherPlayers = { audioBooks.stopForExternalTakeover() }
                    audioBooks.takesOverOtherPlayers = { player.stopForExternalTakeover() }
                    // Benchmark Mode (Phase 3): a stored "run at next launch"
                    // config or a CI launch argument starts a sustained-
                    // synthesis session. The benchmark owns its OWN engine
                    // instance and refuses to coexist with real playback in
                    // spirit — the view warns, and the numbers only mean
                    // anything when nothing else is speaking.
                    BenchmarkModel.shared.autostartIfNeeded()
                    // BookDrop: route landed files into the import
                    // pipelines. Nearby BookDrop itself always comes up
                    // OFF — applyPersistedEnabledState resets the toggle
                    // and the user switches it on when they want to
                    // receive. (`books` was declared beside `notes`
                    // above — the foreground reconcile's
                    // bookResumeHandler shares it.)
                    LocalSendReceiver.shared.router = { @MainActor url in
                        let ext = url.pathExtension.lowercased()
                        if ext == "jex" {
                            do {
                                let outcome = try JexImporter.importArchive(
                                    at: url,
                                    into: notes,
                                    notebooks: NotebooksStore.shared
                                )
                                LocalSendReceiver.shared.reportImport(
                                    name: url.lastPathComponent,
                                    size: 0,
                                    outcome: .imported("\(outcome.notesCreated) notes imported")
                                )
                            } catch {
                                LocalSendReceiver.shared.reportImport(
                                    name: url.lastPathComponent,
                                    size: 0,
                                    outcome: .failed(error.localizedDescription)
                                )
                            }
                            try? FileManager.default.removeItem(at: url)
                            return
                        }
                        // A WAV is exported audio, not a book: land it in
                        // Documents/Exports beside the ones the note export
                        // pipeline writes, so Storage lists it at once.
                        if ext == "wav" {
                            let dir = ExportsStore.exportsDirectory
                            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                            var target = dir.appendingPathComponent(url.lastPathComponent)
                            if FileManager.default.fileExists(atPath: target.path) {
                                target = dir.appendingPathComponent(
                                    String(UUID().uuidString.prefix(6)) + "-" + url.lastPathComponent
                                )
                            }
                            do {
                                try FileManager.default.moveItem(at: url, to: target)
                                LocalSendReceiver.shared.reportImport(
                                    name: target.deletingPathExtension().lastPathComponent,
                                    size: 0,
                                    outcome: .imported("Saved to Exported audio")
                                )
                            } catch {
                                LocalSendReceiver.shared.reportImport(
                                    name: url.lastPathComponent,
                                    size: 0,
                                    outcome: .failed("Could not save the recording")
                                )
                            }
                            return
                        }
                        // Markdown/plain-text (a note shared from another
                        // device) is a NOTE, not a book: the Books importer
                        // would flatten it to a one-chapter EPUB. Everything
                        // else — pdf, audio, epub, office/mobi documents —
                        // keeps its book route.
                        if ["md", "markdown", "txt", "text"].contains(ext),
                           let imported = await ImportService.importText(from: url) {
                            let note = notes.createNote()
                            var updated = note
                            updated.text = SpeechSanitizer.displaySafe(imported.text)
                            notes.update(updated)
                            LocalSendReceiver.shared.reportImport(
                                name: imported.title,
                                size: 0,
                                outcome: .imported("Saved as a note")
                            )
                            try? FileManager.default.removeItem(at: url)
                            return
                        }
                        if let imported = await books.importBook(from: url) {
                            LocalSendReceiver.shared.reportImport(
                                name: imported.title,
                                size: 0,
                                outcome: .imported("Added to Books")
                            )
                            try? FileManager.default.removeItem(at: url)
                        } else {
                            LocalSendReceiver.shared.reportImport(
                                name: url.lastPathComponent,
                                size: 0,
                                outcome: .failed(books.importError ?? "Import failed")
                            )
                        }
                    }
                    LocalSendReceiver.shared.applyPersistedEnabledState()
                    Task { @MainActor in
                        player.wirePlaybackOnce()
                        // ARMED LAST, AFTER WIRING. The hang watchdog is
                        // the only component that watches for a blocked
                        // main thread (a blocked thread also blocks every
                        // timer that runs on it, so nothing in-process
                        // can notice its own freeze). Armed past the first
                        // frame: launch is legitimately slow, and arming
                        // it earlier would trip on LiveContainer's
                        // cold-start stall.
                        //
                        // When it fires: the shelf backfill — the heaviest
                        // main-adjacent work in the app — is cancelled
                        // mid-pass, so the freeze stops being terminal and
                        // clears when the block lifts instead of needing a
                        // hard restart. See HangWatchdog for why it does
                        // not (and must not) relaunch the UI.
                        HangWatchdog.shared.onBlocked = {
                            NotificationCenter.default.post(name: .hangWatchdogFired, object: nil)
                        }
                        HangWatchdog.shared.start()
                    }
                }
                // One mini-player for the whole window; per-screen insets
                // used to ride push/pop transitions and get stuck
                // mid-screen.
                // MUST stay ABOVE the .environmentObject(...) calls: a
                // modifier attached outside the injection node cannot see
                // the injected objects, and GlobalMiniPlayerOverlay's
                // @EnvironmentObject player traps (EnvironmentObject.error
                // → EXC_BREAKPOINT) on the very first layout pass — the
                // confirmed launch crash (device .ips 2026-09-05 17:39).
                .globalMiniPlayer()
                // Landscape flag for the whole tree — drives the lateral
                // playback rails inside the root size observer (both sit
                // inside the environmentObject injection below).
                .landscapeAware()
                // Toast surface — no environment dependency (uses
                // ToastCenter.shared), so it can sit beside the mini-player.
                .appToasts()
                // Pomodoro banner + the app-wide timer tick — same
                // no-environment-dependency contract (PomodoroStore.shared).
                .pomodoroBanner()
                // BookDrop send sheet, app-level: BackupExport/Storage/note
                // swipes/book context menus post .bookDropSendRequest with
                // their selection instead of each hosting its own copy.
                // Attached BEFORE the environmentObject chain for the same
                // reason .globalMiniPlayer() is: the sheet resolves
                // BooksStore/NotesStore from the injections applied below.
                .sheet(item: $bookDropRequest) { request in
                    BookDropSendView(initial: request)
                }
                .onReceive(NotificationCenter.default.publisher(for: .bookDropSendRequest)) { notification in
                    guard let request = notification.object as? BookDropRequest else { return }
                    bookDropRequest = request
                }
                .onReceive(NotificationCenter.default.publisher(for: .miniPlayerJumpToNote)) { _ in
                    selectedTab = .notes
                }
                .onReceive(NotificationCenter.default.publisher(for: .miniPlayerJumpToBook)) { _ in
                    // BooksView listens for the same notification and pushes
                    // the playing book's reader.
                    selectedTab = .books
                }
                .onReceive(NotificationCenter.default.publisher(for: .miniPlayerJumpToExports)) { _ in
                    // Playing export: the Storage screen is its player surface
                    // (SettingsTabView listens for the same notification and
                    // pushes Storage).
                    selectedTab = .settings
                }
                // The widget deep links (speechnotes://resume | new |
                // player?cmd=…). Import URLs keep their owner in
                // NotesListView — both handlers receive every URL, and this
                // one ignores everything DeepLink does not name.
                .onOpenURL { url in
                    DeepLink.handle(url, player: player)
                }
                // Saves are coalesced in NotesStore; the second the app
                // could be suspended is the one moment a pending write must
                // not be lost.
                .onChange(of: scenePhase) { phase in
                    if phase == .background {
                        wasBackgrounded = true
                        // Arm the bounded playback grace while speech is
                        // live: the window that bridges first-chunk
                        // generation and chapter gaps before audio I/O
                        // takes over the assertion. Playback started from any
                        // surface — the note editor, a book reader, the
                        // mini-player — gets the same coverage.
                        player.isAppBackgrounded = true
                        player.beginPlaybackGraceIfNeeded()
                    }
                    // The watchdog is armed only while foregrounded: a
                    // suspended process freezes the probe thread with it,
                    // and measuring across the pause is what logged hours
                    // as one "blocked" incident and cancelled the shelf
                    // backfill on every resume. setActive re-arms with a
                    // fresh baseline, so the pause never enters a
                    // measurement.
                    HangWatchdog.shared.setActive(phase == .active)
                    if phase != .active {
                        notes.flushNow()
                        // Notebooks mirror the notes flush: a rename or delete
                        // pending in the 400 ms debounce must not be lost to
                        // a suspension the moment the app leaves the screen.
                        NotebooksStore.shared.flushNow()
                        // Mid-speech: a bookmark lets playback resume where
                        // it stopped if iOS suspends or kills the process.
                        player.persistPlaybackBookmark()
                        // Audiobook playhead → the book manifest, so a
                        // suspension or kill resumes within the chapter.
                        audioBooks.persistNow()
                    }
                    if phase == .active {
                        // Release the playback grace task in the FOREGROUND
                        // so the NEXT backgrounding arms a FRESH ~30 s
                        // window. Held-over tasks were the 2026-10-23 log's
                        // trap: bg → 6 s foreground peek → bg again got the
                        // FIRST task's expiry clock, not a new one, leaving
                        // the second backgrounding with no grace at all.
                        player.isAppBackgrounded = false
                        player.endPlaybackGraceIfNeeded()
                        // Returning from a REAL backgrounding (the flag is
                        // only armed by .background, so .inactive blips and
                        // the initial activation never reach this):
                        // re-assert a live session, repair the "playing
                        // nothing" wedge, and resume a recent bookmark
                        // (notes AND books) if the process lost its engines.
                        if wasBackgrounded {
                            wasBackgrounded = false
                            player.reconcileOnForeground()
                        }
                        // The idle-timer hold ("Keep Screen On") may be
                        // reset across a suspension — iOS clears app state
                        // on backgrounding paths it does not document. The
                        // holder set survives, so one recompute restores the
                        // truth for whatever surface is still on screen.
                        ScreenAwake.shared.refresh()
                        // Release the playback grace task in the FOREGROUND
                        // so the NEXT backgrounding arms a FRESH ~30 s
                        // window. Held-over tasks were the 2026-10-23 log's
                        // trap: bg → 6 s foreground peek → bg again got the
                        // FIRST task's expiry clock, not a new one, leaving
                        // the second backgrounding with no grace at all.
                        player.endPlaybackGraceIfNeeded()
                    }
                }
                // Environment injection is attached LAST (outermost) so
                // every node below it — TabView content AND the mini-player
                // modifier — resolves @EnvironmentObject.
                .environmentObject(notes)
                .environmentObject(books)
                .environmentObject(player)
                .environmentObject(audioBooks)
                .environmentObject(WavPlayer.shared)
                .environmentObject(theme)
                // The E-Ink flag rides the same outermost node — views read
                // it as @Environment(\.isEInk) to swap styling inline.
                .environment(\.isEInk, theme.isEInk)
                .onChange(of: theme.isEInk) { enabled in
                    // Entering: flatten bars + kill UIKit animation.
                    // Leaving: rebuild the stock chrome and re-enable.
                    EInk.applyChrome(enabled: enabled)
                }
                // First launch only — self-contained, no eager work
                // (LiveContainer launch hygiene).
                .fullScreenCover(isPresented: Binding(
                    get: { !hasOnboarded },
                    set: { if !$0 { hasOnboarded = true } }
                )) {
                    OnboardingView { hasOnboarded = true }
                        .interactiveDismissDisabled()
                }
        }
    }
}
