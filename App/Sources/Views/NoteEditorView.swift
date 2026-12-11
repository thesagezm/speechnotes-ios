import SwiftUI
import SpeechLogic
import UIKit
import UniformTypeIdentifiers

struct NoteEditorView: View {
    let noteId: UUID

    @EnvironmentObject private var notes: NotesStore
    @EnvironmentObject private var player: SpeechPlayer
    @EnvironmentObject private var theme: AppTheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isEInk) private var isEInk
    @State private var draft: String = ""
    @State private var titleDraft: String = ""
    @State private var didLoad = false
    /// Nav-bar title binding: while no explicit title is set, the field
    /// displays the DERIVED first-sentence title (Note.title); the first
    /// keystroke makes it explicit. Empty input falls back to derived.
    private var titleBinding: Binding<String> {
        Binding(
            get: {
                if !titleDraft.isEmpty { return titleDraft }
                return currentNote?.title ?? ""
            },
            set: { titleDraft = $0 }
        )
    }
    @State private var showingSettings = false
    @State private var showingVoicePicker = false
    @State private var showingDeleteConfirm = false
    @State private var textSelection: Range<String.Index>?
    @State private var showingImageSource = false
    @State private var showingPhotoPicker = false
    @State private var showingImageURLPrompt = false
    @State private var showingLinkPrompt = false
    /// Set when a non-engine share (md/txt/pdf) succeeds — drives the same
    /// share sheet the WAV export uses.
    @State private var sharedDocumentURL: URL?
    @State private var pendingLinkLabel: String = ""
    @State private var pendingLinkURL: String = ""
    @State private var imageURLDraft: String = ""
    /// Live caret / selection from MarkdownEditorView (UITextView), UTF-16
    /// offsets. The format bar reads `formattingBarSelection` (a bridged
    /// String.Index binding) so it doesn't need to know the editor is UIKit.
    @State private var selectionUTF16: Range<Int>?
    /// The focus TOKEN the editor watches: bump it and the editor claims
    /// the keyboard (with the caret at the end of the note). It is a token
    /// and not a Bool because the old Bool relay force-resigned on every
    /// re-render, which broke typing and destroyed selections.
    @State private var focusRequest = 0
    /// The nav-bar title field's focus. The editor asks for the keyboard
    /// when the user taps "Edit" — the title yields it, so the two fields
    /// never fight over the first responder (the symptom: a tap into the
    /// note did nothing because the title kept the keyboard).
    @FocusState private var titleFocused: Bool
    /// Slash-command menu state: the trigger (the `/` plus typed filter)
    /// detected at the caret, and the fuzzy-filtered command list. Nil when
    /// no menu is open.
    @State private var slashTrigger: MarkdownSlashMenu.Trigger?
    @State private var slashMatches: [MarkdownSlashMenu.Command] = []
    /// Reading mode's in-app browser for tapped markdown links (the preview
    /// now uses AttributedString links + openURL instead of per-run buttons).
    @State private var safariURL: URL?
    /// Markdown rendering mode — only meaningful when the Render Markdown
    /// setting is on; opens in preview (reading) mode, double-tap to edit.
    @State private var showPreview = true
    @AppStorage("renderMarkdown") private var renderMarkdown = false
    /// Tap-to-hide chrome (immersive reading). PER-SURFACE storage (v1.7
    /// device round 5): the old single app-wide key meant hiding the title
    /// bar in a note also hid it in the epub reader, where the webview
    /// swallows the tap that would bring it back — the user was stranded.
    /// Each reader now hides/shows its own bar independently.
    @AppStorage("immersiveBars.editor") private var immersiveBarsHidden = false
    /// Mirrors PlaybackRail's own storage. The rail is a separate subtree, so
    /// without reading the preference here the HOST would re-flow the reading
    /// column on a different transaction from the one that animates the rail
    /// itself — the content snaps while the capsule glides, which is half of
    /// the "it moved" report on the minimize/maximize round trip.
    @AppStorage("landscapeRailMinimized") private var railMinimized = false

    /// The chrome only ever hides on a READING surface (preview / read-along).
    /// Editing always shows the nav bar: its back button and ⋯ menu are the
    /// only way out of the editor, and round-5 device testing showed a user
    /// who hides the bar in preview and then enters edit mode had no way
    /// back to the notes list until they happened to type (the draft-change
    /// restore). Computing the hidden state off the surface makes the escape
    /// deterministic — entering edit restores the chrome, typing or not.
    private var chromeHidden: Bool {
        guard immersiveBarsHidden else { return false }
        return showsReadAlong || (renderMarkdown && showPreview)
    }

    /// The editor is a READING surface in preview and in read-along; while
    /// editing it is a TYPING surface, and the keyboard already keeps the
    /// screen awake. The Keep Screen On hold keys off this (the rule lives
    /// in `ScreenAwakePolicy`, tested in SpeechLogic) so the hold follows
    /// the surface as the user flips modes — no subtree rebuild.
    private var isReadingSurface: Bool {
        ScreenAwakePolicy.noteIsReadingSurface(
            renderMarkdown: renderMarkdown,
            showPreview: showPreview,
            readAlongShowing: showsReadAlong
        )
    }
    /// Read-along: while THIS note is being spoken, replace the editor with
    /// the sentence-highlighted reader. Toggleable live from the player bar.
    @AppStorage("readAlongEnabled") private var readAlongEnabled = true

    private var showsReadAlong: Bool {
        readAlongEnabled
            && player.readAlongActive
            && player.nowPlayingNoteId == noteId
    }

    /// The note this editor is bound to. Cached in @State: the raw
    /// `first(where:)` over the whole library ran on every body evaluation,
    /// and body evaluations fire per playback progress tick (the player is a
    /// root environment object). Refreshed when the store's version or the
    /// note identity changes — a player tick alone does not.
    @State private var cachedNote: Note?

    private var currentNote: Note? {
        cachedNote ?? notes.notes.first { $0.id == noteId }
    }

    /// The text handed to the engine when markdown rendering is on: syntax
    /// stripped, content intact — no more hearing "hashtag hashtag heading".
    /// With rendering off it's the raw draft. Cached instead of recomputed
    /// per render: body re-renders fire per progress/slider tick and the
    /// whole-draft regex walk froze long notes mid-speech.
    @State private var cachedSpeechText: String = ""
    @State private var cachedWordCount: Int = 0
    /// Debounce task for speech cache updates — running MarkdownText.plainText
    /// synchronously on every keystroke blocked the main thread for long notes.
    @State private var speechCacheTask: Task<Void, Never>?

    private var speechText: String { cachedSpeechText }

    /// Whether speech reads the note CLEAN (markdown stripped) or RAW. Round
    /// 5: follows the note's CURRENT view state, not just the setting —
    /// reading preview → clean rendered text, editing → the raw draft
    /// (hearing "hashtag heading" while editing the raw text is honest; the
    /// old behavior stripped symbols even while the user was editing raw).
    private var rendersForSpeech: Bool {
        renderMarkdown && showPreview
    }

    private func updateSpeechCaches() {
        // Derived through SpeechText so the editor, the mini-player and any
        // other playback entry point hand the engine the SAME string, and so
        // the sanitizer runs here (once, off the play path) rather than at
        // every play tap.
        cachedSpeechText = rendersForSpeech
            ? SpeechText.forText(MarkdownText.plainText(draft))
            : SpeechText.forText(draft)
        cachedWordCount = draft.split(whereSeparator: \.isWhitespace).count
    }

    /// Debounce speech cache updates: MarkdownText.plainText runs a full
    /// regex parse over the whole draft; doing that synchronously per
    /// keystroke blocked the main thread for long notes. Now we wait until
    /// ~300ms after typing stops, run the parse off-main, and hop back to
    /// update the cached values.
    /// Automatic image caching: opening a note pulls every web image it
    /// references into the disk cache in the background, so scrolling the
    /// preview never waits on the network. (The Automatic/Manual setting was
    /// removed 2026-11-19 — nobody ever picked Manual — so this always runs.)
    private func prefetchImagesIfAutomatic() {
        let markdown = draft
        Task.detached(priority: .utility) {
            let urls = RemoteImageStore.remoteImageURLs(in: markdown)
            guard !urls.isEmpty else { return }
            await RemoteImageStore.prefetch(urls)
        }
    }

    private func scheduleSpeechCacheUpdate() {
        speechCacheTask?.cancel()
        let draftCopy = draft
        let render = rendersForSpeech
        speechCacheTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let plainText = await Task.detached(priority: .userInitiated) {
                let spoken = render ? MarkdownText.plainText(draftCopy) : draftCopy
                return SpeechSanitizer.clean(spoken)
            }.value
            let words = await Task.detached(priority: .userInitiated) {
                draftCopy.split(whereSeparator: \.isWhitespace).count
            }.value
            await MainActor.run {
                guard !Task.isCancelled else { return }
                cachedSpeechText = plainText
                cachedWordCount = words
            }
        }
    }

    /// UITextView reports caret changes as UTF-16 offsets; the markdown
    /// formatting bar's API takes a `Range<String.Index>?`. This binding does
    /// the conversion so the bar can read and write selection uniformly.
    private var formattingBarSelection: Binding<Range<String.Index>?> {
        Binding(
            get: {
                guard let r = selectionUTF16 else { return nil }
                guard r.lowerBound >= 0, r.upperBound <= draft.utf16.count,
                      r.lowerBound <= r.upperBound else { return nil }
                guard let lo = String.Index(draft.utf16.index(draft.utf16.startIndex, offsetBy: r.lowerBound), within: draft),
                      let hi = String.Index(draft.utf16.index(draft.utf16.startIndex, offsetBy: r.upperBound), within: draft) else { return nil }
                return lo..<hi
            },
            set: { newValue in
                if let r = newValue {
                    let lo = draft.utf16.distance(from: draft.utf16.startIndex, to: r.lowerBound)
                    let hi = draft.utf16.distance(from: draft.utf16.startIndex, to: r.upperBound)
                    selectionUTF16 = lo..<hi
                } else {
                    selectionUTF16 = nil
                }
            }
        )
    }

    private var voicePickerScope: VoicePickerSheet.Scope {
        switch player.engineKind {
        case .supertonic: return .supertonic
        case .phonon: return .phonon
        case .nanoEdge: return .nanoEdge
        default: return .kokoro
        }
    }

    /// The caret's position within the SPEECH text (what the engine will be
    /// handed), not the raw draft — with markdown rendering on, the spoken
    /// text is the stripped draft and offsets must follow it. Nil when the
    /// caret sits at the very top (nothing to skip) or the selection can't
    /// be mapped. Used by the ⋯ menu's "Play from caret" (way #1 of the
    /// 2026-10-13 start-from-point set).
    private var playFromCaretOffset: Int? {
        playFromCaretOffset(at: selectionUTF16?.lowerBound)
    }

    /// The same mapping for an EXPLICIT offset. The editor's native edit
    /// menu hands over the MENU'S OWN range — the loupe can move the
    /// selection after the last one the editor reported, so the reported
    /// selection is not authoritative and every caller must ask about the
    /// offset it is actually going to play from.
    private func playFromCaretOffset(at offset: Int?) -> Int? {
        // Raw-draft caret → speech-text offset: with rendering off they are
        // the same string; with rendering on, map by prefix — the stripped
        // text is always a subsequence of the draft, and the caret's
        // character position in the draft upper-bounds its position in the
        // stripped text. The snap inside SpeechPlayer makes exact mapping
        // unnecessary — it lands on the sentence boundary anyway.
        guard let offset, offset > 0 else { return nil }
        let rawText = SpeechText.forText(draft)
        guard rawText.utf16.count > 40 else { return nil }
        return min(offset, rawText.utf16.count - 1)
    }

    /// The speech-text offset for a SELECTION's start.
    ///
    /// Unlike the caret, a selection that begins at offset 0 is a real
    /// choice ("read from this word"), so it is not treated as "nothing to
    /// skip" — the ⋯ menu's "Play from caret" stays greyed at the top of
    /// the note, but the selection menu must not punish the reader for
    /// selecting the first line.
    private func playFromSelectionOffset(at offset: Int) -> Int? {
        let rawText = SpeechText.forText(draft)
        let length = rawText.utf16.count
        guard length > 0 else { return nil }
        return min(max(0, offset), length - 1)
    }

    /// Why the ⋯ menu's "Play from caret" cannot run right now (nil = it
    /// can). The entry itself is ALWAYS in the menu: it used to appear only
    /// after the user had tapped into the text AND the caret sat past the
    /// first character, which reads as "the option is missing" — the
    /// 2026-11-23 device report. A permanently visible entry that explains
    /// itself when it is greyed out is discoverable; a menu item that
    /// appears and disappears is not.
    private var playFromCaretUnavailableReason: String? {
        if player.state != .idle {
            return String(localized: "Play from caret (stop playback first)")
        }
        if selectionUTF16 == nil {
            return String(localized: "Play from caret (tap into the note first)")
        }
        if selectionUTF16?.lowerBound == 0 {
            return String(localized: "Play from caret (the caret is at the top)")
        }
        if playFromCaretOffset == nil {
            return String(localized: "Play from caret (add a little more text first)")
        }
        return nil
    }

    private var draftWordCount: Int { cachedWordCount }

    /// Put the keyboard in the editor, with the caret at the end of the
    /// note. This is what makes "I want to type" ONE tap: the "Edit"
    /// button switches to the editor AND hands it the keyboard, so the
    /// user does not have to find the text and tap it again.
    private func focusEditor() {
        // The title field gives up the keyboard first — two fields
        // fighting over the first responder is what made the first tap
        // into the note do nothing.
        titleFocused = false
        focusRequest &+= 1
    }

    /// The reading view's "Edit" button — flat paper on E-Ink, a soft
    /// disc elsewhere. ICON ONLY: the labelled capsule ("Edit" + pencil)
    /// was wide enough to cover the note's first lines while reading,
    /// which is what the reader complained about. The pencil alone says
    /// the same thing and takes a corner; the accessibility label below
    /// still names the action.
    private var editButtonLabel: some View {
        let label = Image(systemName: "pencil")
            .font(.subheadline.weight(.semibold))
            .frame(width: 34, height: 34)
            .background {
                if isEInk {
                    // Flat paper with an ink hairline — the E-Ink rules
                    // keep their flatness.
                    Circle()
                        .fill(EInk.paper)
                        .overlay(Circle().strokeBorder(EInk.ink, lineWidth: EInk.hairline))
                } else {
                    Circle().fill(.regularMaterial)
                }
            }
            .overlay {
                if !isEInk {
                    Circle().strokeBorder(Color.primary.opacity(0.08))
                }
            }
        return Group {
            if isEInk {
                label
            } else {
                label.shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            }
        }
    }

    /// "412 words · ~3 min listen" — live stats for the keyboard bar.
    private var draftStats: String {
        let words = draftWordCount
        guard words > 0 else { return "0 words" }
        let minutes = max(1, Int((Double(words) / 145).rounded()))
        return "\(words) words · ~\(minutes) min listen"
    }

    /// Play/pause icon for the keyboard toolbar — mirrors PlayerControlsBar.
    private var keyboardPlayIcon: String {
        switch player.state {
        case .generating: return "hourglass"
        case .speaking: return "pause.fill"
        case .paused, .idle: return "play.fill"
        }
    }

    /// Disabled state for the keyboard Speak button.
    private var keyboardPlayDisabled: Bool {
        player.isExporting
            || player.state == .idle
                && speechText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Content + controls, ONE identity across orientations.
    ///
    /// The 2026-10-08 restructure (round-trip distortion + rotation freeze
    /// reports): `editorContent` sits at one stable position in the tree —
    /// child 0 of the ZStack in BOTH orientations. The old
    /// portrait-VStack / landscape-HStack branches placed it at two
    /// DIFFERENT positions, and SwiftUI's structural identity is
    /// positional: every rotation tore the subtree down and rebuilt it.
    /// The preview's parse cache died with it (a full synchronous
    /// re-parse of a long rich note on the main thread — the rotation
    /// freeze), and the UITextView was remounted from scratch (caret,
    /// scroll position and first responder gone). Only the cheap control
    /// strip re-arranges now, as an overlay.
    ///
    /// The landscape rail is an overlay SIBLING, not a layout participant:
    /// the reading column pads its own trailing edge by the rail's
    /// documented column width (`hostColumnWidth`, the same function every
    /// other surface reads), so there is no width negotiation between
    /// flexible content and the rail to corrupt. The old HStack split
    /// negotiated: content that claimed more than its leftover share made
    /// the HStack over-wide, and GeometryReader CENTERED the over-wide
    /// child — "the whole screen moved right, the rail was half off the
    /// edge", persisting across rotation because the bad width claim
    /// survived in @State until the editor unmounted. An overlay cannot
    /// push anything.
    @ViewBuilder
    private var editorLayout: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            ZStack(alignment: .bottomLeading) {
                editorContent
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if !landscape {
                            PlayerControlsBar(
                                speechText: speechText,
                                note: currentNote,
                                onBeforeToggle: { if player.state == .idle { updateSpeechCaches() } }
                            )
                        }
                    }
                    // The rail's column is a promise the CONTENT honours
                    // directly — same width function the rail pins itself
                    // with, so the two can never disagree.
                    .padding(.trailing, landscape ? PlaybackRail.hostColumnWidth(minimized: railMinimized) : 0)
                if landscape {
                    editorRail
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                }
            }
            .animation(.easeInOut(duration: 0.22), value: landscape)
            // The reading column re-flows on the rail's own spring
            // (PlaybackRail.body swaps on the same value), so the padding
            // and the capsule move on one clock. Each property is animated
            // by exactly ONE modifier — the old arrangement drove the rail's
            // frame from two nested springs, and an interrupted double-drive
            // could commit an intermediate frame.
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: railMinimized)
        }
    }

    /// The editor's surface without controls attached — shared by both
    /// orientations so read-along / preview / edit switching behaves the same.
    @ViewBuilder
    private var editorContent: some View {
        Group {
            if showsReadAlong {
                // Read-along is pure reading — tap toggles the immersive
                // chrome, same as the preview and the book readers. A tap on
                // a PARAGRAPH (2026-10-13, way #2 of the start-from-point
                // set) starts speech from that paragraph's start instead:
                // the row start is the exact UTF-16 offset playFrom expects.
                ReadAlongView(
                    text: player.activeSpeechText ?? "",
                    activeRange: player.readAlongRange,
                    textScale: theme.previewTextScale,
                    onTapParagraph: { offset in
                        Haptics.tap()
                        updateSpeechCaches()
                        player.playFrom(
                            SpeechText.forText(speechText),
                            at: offset,
                            note: currentNote
                        )
                    }
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    Haptics.tap()
                    immersiveBarsHidden.toggle()
                }
            } else if renderMarkdown && showPreview {
                markdownPreview
            } else {
                // Editing: a tap is caret placement, no gesture here — but the
                // chrome still hides on the shared preference, set from a
                // reading surface, so leaving reading mode doesn't slam the
                // bars back. Entering edit mode restores them.
                editBody
            }
        }
    }

    /// Trailing rail carrying this note's playback controls in landscape.
    /// `observesPlayer` — the rail reads play state live from the shared
    /// SpeechPlayer (its own @EnvironmentObject) instead of waiting for this
    /// view to re-evaluate. The bug it fixes: the landscape play glyph
    /// stopped tracking taps "after a click or two" while the audio kept
    /// starting/stopping fine — the rail's inputs were snap-shotted when
    /// THIS body last ran, and a body that doesn't re-run can't refresh
    /// them. Progress and generating now tick live, same as the portrait
    /// PlayerControlsBar.
    private var editorRail: some View {
        PlaybackRail(
            action: PlaybackRail.Action(
                onChangeVoice: {
                    NotificationCenter.default.post(name: .requestVoicePicker, object: nil)
                },
                onTogglePlay: {
                    // Speak-time flush — the same synchronous cache update the
                    // portrait bar's onBeforeToggle performs, so the engine
                    // hears edits made in the last 300 ms.
                    if player.state == .idle { updateSpeechCaches() }
                    player.togglePlay(SpeechText.forText(speechText), note: currentNote)
                },
                onStop: { player.stop() },
                onToggleReadAlong: { readAlongEnabled.toggle() },
                readAlongOn: readAlongEnabled,
                rate: player.rateMultiplier,
                onRateChange: { player.rateMultiplier = $0 },
                onStepBack: { stepSpeechFromRail(-1) },
                onStepForward: { stepSpeechFromRail(1) }
            ),
            voiceLabel: player.currentVoiceDescription,
            progress: player.progress,
            isGenerating: player.state == .generating,
            isPlayEnabled: !player.isExporting
                && !(player.state == .idle
                     && speechText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
            sessionActive: player.state == .speaking
                || player.state == .paused
                || player.state == .generating,
            observesPlayer: true
        )
    }

    /// Sentence rewind/forward from the LANDSCAPE rail — the same math the
    /// portrait bar's stepSpeechSentence runs, living here because the rail's
    /// callbacks close over the editor (the bar owns its copy; the editor's
    /// speech-text cache is the one this view refreshes).
    private func stepSpeechFromRail(_ delta: Int) {
        guard delta == -1 || delta == 1 else { return }
        guard let range = player.readAlongRange,
              let full = player.activeSpeechText, !full.isEmpty else { return }
        let pieces = SentenceChunker.sentencePieces(in: full)
        guard !pieces.isEmpty else { return }
        let target: (offset: Int, endOffset: Int)?
        if delta == 1 {
            target = pieces.first(where: { $0.offset > range.lowerBound })
        } else {
            target = pieces.lastIndex(where: { $0.offset < range.lowerBound }).map { pieces[$0] }
        }
        guard let target else {
            if delta == -1 {
                player.restartFromBeginning(full, note: currentNote)
            }
            return
        }
        player.playFrom(full, at: target.offset, note: currentNote)
    }

    var body: some View {
        // Landscape moves the playback controls to a trailing rail; portrait
        // keeps the bottom PlayerControlsBar. Both drive the exact same player
        // actions — only the placement differs (user request). The chrome
        // (title, toolbar, sheets, lifecycle) is one shared chain either way.
        //
        // Immersive chrome: while READING (preview / read-along) a single tap
        // on the content hides the nav bar + title, another tap brings it
        // back. The editing branch has no tap gesture — a tap there is caret
        // placement — but still hides the same chrome when the preference is
        // on, so leaving edit mode doesn't slam the bars back.
        editorLayout
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(chromeHidden ? .hidden : .visible, for: .navigationBar)
            .immersiveTabBar(chromeHidden)
            // Switching between preview (speech reads clean) and edit (speech
            // reads raw) changes what the engine should hear — refresh the
            // speech cache for the new state. The refresh is SYNCHRONOUS
            // here (not debounced): the preview's "Read from here" maps the
            // selection onto the cached speech text, and a cache that is
            // still empty for the first 300 ms would silently drop the
            // menu item. One markdown parse on an explicit toggle costs the
            // same as the preview's own parse.
            .onChange(of: showPreview) { _ in updateSpeechCaches() }
            .toolbar {
                // The title lives IN the nav bar — centered between the back
                // button and the ⋯ menu — instead of occupying a content row
                // (user request: more vertical space for the note itself).
                ToolbarItem(placement: .principal) {
                    TextField("Title", text: titleBinding)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .submitLabel(.done)
                        .focused($titleFocused)
                        .onChange(of: titleDraft) { _ in scheduleDraftSync() }
                }
                editorToolbar
            }
        // While THIS editor is on top and the speaking note is this note,
        // the editor's own PlayerControlsBar is the player UI — suppress the
        // global mini-player so the two never stack at the bottom.
        .keepScreenAwake(.noteReader, isActive: isReadingSurface)
        .onAppear {
            player.miniPlayerSuppressed = (player.nowPlayingNoteId == noteId)
            prefetchImagesIfAutomatic()
        }
        .onDisappear { player.miniPlayerSuppressed = false }
        .onChange(of: player.nowPlayingNoteId) { _ in
            player.miniPlayerSuppressed = (player.nowPlayingNoteId == noteId)
        }
        .onReceive(NotificationCenter.default.publisher(for: .requestVoicePicker)) { _ in
            showingVoicePicker = true
        }
        .confirmationDialog(
            "Delete this note?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete note", role: .destructive) {
                player.stop()
                notes.delete(noteId: noteId)
                // Images intentionally survive the soft delete: a note in
                // the recycle bin can be recovered whole. They go with the
                // note when the bin purges it (NotesStore.purge).
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showingSettings) {
            // The old modal was a second copy of the speech settings (engine,
            // voice, models) that drifted from the real screen — present the
            // real one, wrapped for sheet presentation.
            NavigationStack {
                SpeechSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Done") { showingSettings = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showingVoicePicker) {
            VoicePickerSheet(scope: voicePickerScope)
                .environmentObject(player)
        }
        .sheet(isPresented: shareSheetBinding) {
            if let url = player.shareURL ?? sharedDocumentURL {
                ShareSheet(items: [url])
            }
        }
        .confirmationDialog("Insert image", isPresented: $showingImageSource, titleVisibility: .visible) {
            Button("Choose from Photos") { showingPhotoPicker = true }
            Button("Paste from Clipboard") { pasteImageFromClipboard() }
            Button("From URL…") { showingImageURLPrompt = true }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showingPhotoPicker) {
            ImagePicker { data, ext in
                Task { @MainActor in
                    let fragment = await MarkdownImageInserter(noteId: noteId).store(data: data, ext: ext, alt: "image")
                    if let fragment { insertAtCaret(fragment) }
                }
            }
        }
        .alert("Insert from URL", isPresented: $showingImageURLPrompt) {
            TextField("https://…", text: $imageURLDraft)
            Button("Insert") {
                guard let url = URL(string: imageURLDraft) else { return }
                Task { @MainActor in
                    let fragment = await MarkdownImageInserter(noteId: noteId).storeFromURL(url, alt: "image")
                    insertAtCaret(fragment)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("We'll download the image once and store it locally.")
        }
        .alert("Insert link", isPresented: $showingLinkPrompt) {
            TextField("Label", text: $pendingLinkLabel)
            TextField("https://…", text: $pendingLinkURL)
            Button("Insert") {
                insertAtCaret("[\(pendingLinkLabel)](\(pendingLinkURL))")
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("We'll make the label tappable in the reading view.")
        }
        .alert("Export failed", isPresented: exportErrorBinding) {
            Button("OK") { player.dismissExportError() }
        } message: {
            Text(exportErrorMessage ?? "")
        }
        .onAppear {
            guard !didLoad else { return }
            cachedNote = notes.notes.first { $0.id == noteId }
            draft = currentNote?.text ?? ""
            titleDraft = currentNote?.explicitTitle ?? ""
            didLoad = true
            // Off-main, like the typed-path update below: a synchronous
            // MarkdownText.plainText over a long draft ran during the push
            // itself — the "a note takes a moment to open" report. The play
            // path is safe: it re-derives the text if the cache is still
            // empty, and a tap within the first fractions of a second is
            // unreachable through the transition anyway.
            scheduleSpeechCacheUpdate()
        }
        // Keep the cached note fresh on real store mutations only — the
        // player's progress ticks never reach this hook.
        .onChange(of: notes.version) { _ in
            let fresh = notes.notes.first { $0.id == noteId }
            if fresh?.text != cachedNote?.text
                || fresh?.explicitTitle != cachedNote?.explicitTitle
                || (fresh == nil) != (cachedNote == nil) {
                cachedNote = fresh
            }
        }
        .onDisappear {
            draftSyncTask?.cancel()
            draftSyncTask = nil
            speechCacheTask?.cancel()
            speechCacheTask = nil
            // A note created and abandoned within seconds (mis-tap on +)
            // must not litter the list as "Untitled note" forever. Older
            // notes are always saved — clearing one out is deliberate.
            if let note = currentNote,
               Date().timeIntervalSince(note.createdAt) < 10,
               draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               titleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                notes.purge(noteId: noteId)
                NoteImageStore.removeAllImages(for: noteId)
            } else {
                saveDraft()
            }
            notes.flushNow()
        }
        .onChange(of: player.shareURL) { newValue in
            if newValue != nil { Haptics.success() }
        }
        .onChange(of: renderMarkdown) { _ in
            // Reading the setting directly recomputes the full-text regex —
            // fine on an explicit user toggle (this used to run per keystroke).
            scheduleSpeechCacheUpdate()
            if renderMarkdown { showPreview = true }
        }
    }

    // MARK: - Export helpers

    private var canExport: Bool {
        !player.usingSystemFallback
            && player.engineKind != .system
            && !player.isExporting
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var exportErrorMessage: String? {
        if case .failed(let message) = player.exportState { return message }
        return nil
    }

    private var exportErrorBinding: Binding<Bool> {
        Binding(
            get: { exportErrorMessage != nil },
            set: { if !$0 { player.dismissExportError() } }
        )
    }

    // MARK: - Non-audio share (md / txt / pdf)

    private enum ShareFormat {
        case markdown
        case plainText
        case pdf
    }

    /// Writes the note body (or its rendered form) into a temp file and
    /// presents the system share sheet. PDF needs a renderer; a raw-text
    /// UIMarkup shortcut would read "like the note reads aloud" but fall
    /// apart on CJK and long unbroken lines.
    private func shareNoteAs(_ format: ShareFormat) {
        guard let note = currentNote else { return }
        updateSpeechCaches()
        let title = note.title.isEmpty ? "note" : Self.safeFilename(note.title)
        let tempDir = FileManager.default.temporaryDirectory
        switch format {
        case .markdown:
            let url = tempDir.appendingPathComponent("\(title).md")
            try? draft.write(to: url, atomically: true, encoding: .utf8)
            sharedDocumentURL = url
        case .plainText:
            let url = tempDir.appendingPathComponent("\(title).txt")
            // The DISPLAY form, not the spoken one: a shared text file is a
            // document the recipient READS, so a formula must arrive as
            // "E = mc²", not as the engine's "E equals mc to the power of 2".
            try? MarkdownText.displayText(draft).write(to: url, atomically: true, encoding: .utf8)
            sharedDocumentURL = url
        case .pdf:
            // Same reasoning: the PDF is a rendered page, so it carries the
            // glyphs a reader expects to see.
            let text = MarkdownText.displayText(draft)
            let renderer = UIPrintPageRenderer()
            let formatter = UIMarkupTextPrintFormatter(markupText: Self.htmlBody(for: text, title: note.title))
            renderer.addPrintFormatter(formatter, startingAtPageAt: 0)
            let pageSize = CGSize(width: 612, height: 792) // US Letter
            renderer.setValue(NSValue(cgRect: CGRect(origin: .zero, size: pageSize)), forKey: "paperRect")
            renderer.setValue(NSValue(cgRect: CGRect(origin: .zero, size: pageSize).insetBy(dx: 48, dy: 48)), forKey: "printableRect")
            let data = NSMutableData()
            UIGraphicsBeginPDFContextToData(data, .zero, nil)
            UIGraphicsBeginPDFPage()
            renderer.drawPrintFormatter(formatter, forPageAt: 0)
            var page = 1
            while page < renderer.numberOfPages {
                UIGraphicsBeginPDFPage()
                renderer.drawPrintFormatter(formatter, forPageAt: page)
                page += 1
            }
            UIGraphicsEndPDFContext()
            let url = tempDir.appendingPathComponent("\(title).pdf")
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                return
            }
            sharedDocumentURL = url
        }
    }

    private static func safeFilename(_ text: String) -> String {
        let cleaned = text.reduce(into: "") { partial, char in
            partial.append(char.isLetter || char.isNumber || char == "-" || char == "_" ? char : "_")
        }
        return cleaned.isEmpty ? "note" : String(cleaned.prefix(60))
    }

    private static func htmlBody(for plainText: String, title: String) -> String {
        let escaped = plainText
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let paragraphs = escaped.components(separatedBy: "\n\n")
            .map { "<p>\($0.replacingOccurrences(of: "\n", with: "<br/>"))</p>" }
            .joined()
        return """
        <html><head><meta charset="utf-8"><style>
          body { font-family: -apple-system; font-size: 12pt; line-height: 1.5; color: #111; }
          h1 { font-size: 20pt; margin-bottom: 12px; }
        </style></head>
        <body><h1>\(title)</h1>\(paragraphs)</body></html>
        """
    }

    private var shareSheetBinding: Binding<Bool> {
        Binding(
            get: { player.shareURL != nil || sharedDocumentURL != nil },
            set: { if !$0 { player.shareURL = nil; sharedDocumentURL = nil } }
        )
    }

    // MARK: - Title field

    /// Editable note title; blank falls back to the first-line-derived title.
    @ViewBuilder

    // MARK: - Markdown preview

    /// Reading mode for markdown notes: block-rendered layout via
    /// MarkdownPreviewView; tap anywhere to return to editing.
    private var markdownPreview: some View {
        ZStack(alignment: .topTrailing) {
            MarkdownPreviewView(
                markdown: draft,
                speechText: speechText,
                // "Read from here": the native selection menu on the prose
                // (the preview's UITextView surface) maps the selection
                // onto this note's speech text and starts the engine
                // there.
                onReadFromHere: { offset in
                    Haptics.tap()
                    player.playFrom(
                        SpeechText.forText(speechText),
                        at: offset,
                        note: currentNote
                    )
                }
            )
                // ONE simultaneous tap for the chrome toggle. The old pair
                // (a double-tap to edit + a single tap to toggle) attached
                // PLAIN gestures to the whole preview container, and a
                // container gesture competes with — and can swallow — the
                // child's own selection gesture: double-tap-to-select-a-word
                // and double-tap-to-edit fought over the same touch, and the
                // selection never took hold. `simultaneousGesture` lets the
                // child's selection win while the chrome still toggles.
                //
                // Double-tap-to-edit is GONE from the content: it collides
                // with double-tap-to-select-a-word (the very gesture a reader
                // needs to copy a phrase), and the pencil button in the
                // corner already switches to edit mode.
                .simultaneousGesture(
                    TapGesture(count: 1).onEnded {
                        Haptics.tap()
                        immersiveBarsHidden.toggle()
                    }
                )
            // The way INTO the editor. It used to be a bare pencil glyph at
            // 40% opacity in the corner: in the reading view a tap does
            // nothing but toggle the chrome, so a user who wanted to type
            // tapped the note again and again ("to start typing something
            // one may need to click a number of times"). The button hands
            // the keyboard to the editor — one tap from reading to typing —
            // and it is ICON ONLY, so it stops covering the note's first
            // lines.
            Button {
                Haptics.tap()
                showPreview = false
                immersiveBarsHidden = false
                focusEditor()
            } label: {
                editButtonLabel
            }
            .buttonStyle(.plain)
            .padding(8)
            .accessibilityLabel("Edit note")
            .accessibilityHint("Switch to edit mode and start typing")
        }
        .environmentObject(theme)
        .environment(\.noteId, noteId)
        .environment(\.openURL, OpenURLAction { url in
            safariURL = url
            return .handled
        })
        .sheet(item: $safariURL) { url in
            SafariSheet(url: url)
                .ignoresSafeArea()
        }
    }

    /// Edit branch extracted from `body` so SwiftUI's type checker doesn't
    /// time out on the long modifier chain.
    @ViewBuilder
    private var editBody: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                MarkdownEditorView(
                    text: $draft,
                    selection: $selectionUTF16,
                    onCaretMoved: { updateSlashMenu() },
                    textScale: theme.previewTextScale,
                    // "Play from selection" rides the built-in long-press
                    // menu (the same logic as the ⋯ menu's "Play from
                    // caret"). The offset handed over is the MENU'S OWN
                    // range — the loupe can move the selection after the
                    // editor last reported one.
                    //
                    // The memberwise initializer takes the arguments in
                    // DECLARATION order (canPlayFromSelection before
                    // focusRequest) — Swift rejects a call that reorders
                    // them, which is why these two sit here.
                    canPlayFromSelection: { offset in
                        player.state == .idle && playFromSelectionOffset(at: offset) != nil
                    },
                    onPlayFromSelection: { offset in
                        guard let caret = playFromSelectionOffset(at: offset), player.state == .idle else { return }
                        Haptics.tap()
                        updateSpeechCaches()
                        player.playFrom(
                            SpeechText.forText(speechText),
                            at: caret,
                            note: currentNote
                        )
                    },
                    // The focus token: "Edit" bumps it, the editor takes
                    // the keyboard. The title field yields the moment the
                    // editor has it.
                    focusRequest: focusRequest,
                    onFocusChanged: { focused in
                        if focused { titleFocused = false }
                    }
                )
                .font(.body)
                .padding(.horizontal, 12)
                .onChange(of: draft) { _ in
                    scheduleDraftSync()
                    scheduleSpeechCacheUpdate()
                    // Editing restores the hidden chrome — the toolbar and
                    // title are needed to format and to reach the ⋯ menu.
                    // Tied to a real edit, not to a caret move: a caret move
                    // fires on entry to the editor and would cancel the tap
                    // that just hid the bars.
                    if immersiveBarsHidden { immersiveBarsHidden = false }
                }
                if slashTrigger != nil, !slashMatches.isEmpty {
                    slashMenuOverlay
                }
            }
            if renderMarkdown {
                MarkdownFormattingBar(
                    draft: $draft,
                    selection: formattingBarSelection,
                    insertImage: { showingImageSource = true },
                    insertLink: { label, url in
                        pendingLinkLabel = label
                        pendingLinkURL = url
                        showingLinkPrompt = true
                    }
                )
            }
        }
    }

    // MARK: - Slash menu

    /// Re-scan for a slash trigger at the caret. Runs on every caret move
    /// (cheap: one line-scan + filter over 18 commands); closes the menu the
    /// moment the caret context stops matching.
    private func updateSlashMenu() {
        guard !showsReadAlong else {
            if slashTrigger != nil { closeSlashMenu() }
            return
        }
        // Restoring the chrome here would fight the immersive toggle: the
        // caret moves on entry to the editor, immediately after a tap that
        // just hid the bars. So the restore is tied to TYPING instead (see
        // editBody's onChange of draft) — an edit needs the toolbar; a tap
        // that hid the chrome must win.
        let caret = selectionUTF16?.lowerBound ?? draft.utf16.count
        guard let trigger = MarkdownSlashMenu.detect(in: draft, caretOffset: caret) else {
            if slashTrigger != nil { closeSlashMenu() }
            return
        }
        // The typed filter is everything between the "/" and the caret.
        let prefix = String(draft[trigger.slashIndex..<trigger.cursorIndex].dropFirst())
        slashMatches = MarkdownSlashMenu.filter(prefix: prefix)
        slashTrigger = trigger
    }

    private func closeSlashMenu() {
        slashTrigger = nil
        slashMatches = []
    }

    private func applySlashCommand(_ command: MarkdownSlashMenu.Command) {
        guard let trigger = slashTrigger else { return }
        let result = MarkdownSlashMenu.apply(
            command,
            in: draft,
            trigger: trigger,
            caret: selectionUTF16?.lowerBound,
            selection: selectionUTF16
        )
        draft = result.draft
        if let selection = result.selectionUtf16 {
            selectionUTF16 = selection
        } else {
            selectionUTF16 = result.caretUtf16..<result.caretUtf16
        }
        closeSlashMenu()
        Haptics.tap()
        scheduleDraftSync()
        scheduleSpeechCacheUpdate()
    }

    /// Floating command list anchored to the editor's bottom edge (just
    /// above the formatting bar / keyboard).
    private var slashMenuOverlay: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(slashMatches.prefix(6))) { command in
                    Button {
                        applySlashCommand(command)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: command.symbol)
                                .frame(width: 22)
                                .foregroundStyle(Color.accentColor)
                            Text(command.label)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider()
                        .padding(.leading, 44)
                }
            }
        }
        .frame(maxHeight: 260)
        .background {
            // E-Ink: flat paper card with an ink hairline — no material, no
            // shadow, no rounding.
            if isEInk {
                EInk.surface
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            }
        }
        .overlay {
            if !isEInk {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08))
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .accessibilityLabel("Markdown commands")
    }

    /// Toolbar extracted for the same reason as `editBody`.
    @ToolbarContentBuilder
    private var editorToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                if renderMarkdown {
                    Button {
                        Haptics.tap()
                        showPreview.toggle()
                        if !showPreview {
                            saveDraft()
                            // Switching INTO the editor is a request to
                            // write — hand over the keyboard so the user
                            // can type right away.
                            focusEditor()
                        }
                    } label: {
                        Label(
                            showPreview ? "Edit note" : "Preview markdown",
                            systemImage: showPreview ? "pencil.circle" : "eye.circle"
                        )
                    }
                }
                Button {
                    Haptics.tap()
                    // Flush any pending draft changes so the exported text is
                    // what the user just wrote, not whatever the 400 ms
                    // debounce last committed.
                    updateSpeechCaches()
                    player.export(speechText, title: currentNote?.title)
                } label: {
                    if case .running(let progress) = player.exportState {
                        Label("Exporting… \(Int(progress * 100))%", systemImage: "square.and.arrow.up")
                    } else {
                        Label("Export WAV", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(!canExport)
                Button {
                    Haptics.tap()
                    shareNoteAs(.markdown)
                } label: {
                    Label("Share as Markdown", systemImage: "doc.text")
                }
                Button {
                    Haptics.tap()
                    shareNoteAs(.plainText)
                } label: {
                    Label("Share as plain text", systemImage: "doc.plaintext")
                }
                Button {
                    Haptics.tap()
                    shareNoteAs(.pdf)
                } label: {
                    Label("Share as PDF", systemImage: "doc.richtext")
                }
                Button {
                    showingSettings = true
                } label: {
                    Label("Speech settings", systemImage: "speaker.wave.2")
                }
                // Play from the caret / selection (2026-10-13, way #1 of the
                // start-from-point set): the editor KNOWS where the cursor is
                // (selectionUTF16 tracks it live), so "speak from here" is
                // one menu tap — no selection gymnastics. The offset is
                // snapped to a sentence boundary inside SpeechPlayer, so a
                // caret mid-word still starts on the sentence it sits in.
                //
                // The entry is ALWAYS here. It used to be conditional, so it
                // only appeared after the user had tapped into the text AND
                // the caret sat past the first character — which the user
                // read as "the option is missing". Disabled with a reason
                // beats hidden.
                if let caret = playFromCaretOffset, player.state == .idle {
                    Button {
                        Haptics.tap()
                        updateSpeechCaches()
                        player.playFrom(
                            SpeechText.forText(speechText),
                            at: caret,
                            note: currentNote
                        )
                    } label: {
                        Label("Play from caret", systemImage: "play.circle")
                    }
                } else {
                    Button {
                        // Unreachable while disabled — the entry turns
                        // live the moment its reason is gone.
                    } label: {
                        Label(
                            playFromCaretUnavailableReason ?? "Play from caret",
                            systemImage: "play.circle"
                        )
                    }
                    .disabled(true)
                }
                if player.hasResumeOption(for: noteId, text: speechText) {
                    Button {
                        Haptics.tap()
                        player.restartFromBeginning(SpeechText.forText(speechText), note: currentNote)
                    } label: {
                        Label("Restart from beginning", systemImage: "gobackward")
                    }
                }
                Divider()
                Button(role: .destructive) {
                    showingDeleteConfirm = true
                } label: {
                    Label("Delete note", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        ToolbarItemGroup(placement: .keyboard) {
            Button {
                Haptics.tap()
                // Speak-time flush: recompute synchronously so the text the
                // engine hears includes edits made in the last 300ms (the
                // debounce exists for per-keystroke cost, not for an explicit
                // user action — one plainText walk at tap time is the same
                // work the scheduled pass would do anyway).
                updateSpeechCaches()
                player.togglePlay(SpeechText.forText(speechText), note: currentNote)
            } label: {
                Label(
                    player.state == .speaking ? "Pause" : "Speak",
                    systemImage: keyboardPlayIcon
                )
            }
            .disabled(keyboardPlayDisabled)

            Spacer()

            Text(draftStats)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Controls

    private func saveDraft() {
        guard var note = currentNote else { return }
        let trimmedTitle = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTitle = trimmedTitle.isEmpty ? nil : trimmedTitle
        guard note.text != draft || note.explicitTitle != newTitle else { return }
        note.text = draft
        note.explicitTitle = newTitle
        notes.update(note)
        // Drop cached images the markdown no longer references.
        NoteImageStore.prune(noteId: noteId, markdown: draft)
    }

    /// Pushing the draft into the store re-sorts and re-renders the whole
    /// notes list; doing that per keystroke was a big part of the editor lag.
    /// The sync (and the debounced disk write behind it) lands shortly after
    /// typing pauses, and immediately when the editor goes away.
    @State private var draftSyncTask: Task<Void, Never>?

    private func scheduleDraftSync() {
        draftSyncTask?.cancel()
        draftSyncTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            saveDraft()
            // plainText() is a full-document regex pass — keep it with the
            // debounce instead of running it per keystroke.
            scheduleSpeechCacheUpdate()
        }
    }

    /// Insert `fragment` at the current caret (replaces any selection).
    /// Used by the formatting bar / image picker / link prompt.
    private func insertAtCaret(_ fragment: String) {
        let utf16: Range<Int> = selectionUTF16 ?? (draft.utf16.count..<draft.utf16.count)
        guard utf16.lowerBound >= 0, utf16.upperBound <= draft.utf16.count,
              utf16.lowerBound <= utf16.upperBound else { return }
        guard let lo = String.Index(draft.utf16.index(draft.utf16.startIndex, offsetBy: utf16.lowerBound), within: draft),
              let hi = String.Index(draft.utf16.index(draft.utf16.startIndex, offsetBy: utf16.upperBound), within: draft) else { return }
        let range: Range<String.Index> = lo..<hi
        var updated = draft
        updated.replaceSubrange(range, with: fragment)
        let insertEndUtf16 = updated.utf16.distance(from: updated.startIndex, to: range.lowerBound) + fragment.utf16.count
        draft = updated
        if let idx = updated.utf16.index(updated.utf16.startIndex, offsetBy: insertEndUtf16, limitedBy: updated.utf16.endIndex).flatMap({ String.Index($0, within: updated) }) {
            let caret = updated.utf16.distance(from: updated.utf16.startIndex, to: idx)
            selectionUTF16 = caret..<caret
        }
        scheduleDraftSync()
        scheduleSpeechCacheUpdate()
        Haptics.tap()
    }

    /// Try to paste an image from the clipboard. Supports both PNG (most
    /// common) and any NSItemProvider variant that carries image data.
    private func pasteImageFromClipboard() {
        let pb = UIPasteboard.general
        guard pb.hasImages, let image = pb.image else {
            Haptics.warning()
            return
        }
        guard let data = image.pngData() else { return }
        Task { @MainActor in
            let fragment = await MarkdownImageInserter(noteId: noteId).store(data: data, ext: "png", alt: "image")
            if let fragment { insertAtCaret(fragment) }
        }
    }
}
