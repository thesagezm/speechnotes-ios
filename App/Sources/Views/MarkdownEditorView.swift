import SwiftUI
import UIKit
/// UIKit-backed markdown editor that reports live selection + caret position.
///
/// SwiftUI's `TextEditor` on iOS 18 does not surface selection changes, which
/// is why the markdown formatting bar (bold / italic / bullet / ...) silently
/// operated at end-of-text. `UITextView` reports both `text` and `selection`
/// via its delegate — Joplin's mobile editor uses the same `onSelectionChange`
/// pattern (just React Native's wrapper around UITextView).
struct MarkdownEditorView: UIViewRepresentable {
    @Binding var text: String
    /// Live selection as a UTF-16 offset range. Drives the formatting bar.
    @Binding var selection: Range<Int>?
    /// Caret moved — used by the slash-menu detector to re-scan for `/`.
    var onCaretMoved: (() -> Void)?
    /// User-selected reading size, forwarded to the UITextView's font so the
    /// edit buffer matches the preview scale.
    var textScale: CGFloat = 1.0
    /// Whether "Play from selection" may appear in the built-in selection
    /// menu right now — UIKit asks this each time the menu builds, for the
    /// menu's OWN range (the loupe can move the selection after the last
    /// one the editor reported, so the reported range is not authoritative).
    /// The argument is the selection's start, as a UTF-16 offset into the
    /// editor's text.
    var canPlayFromSelection: ((Int) -> Bool)? = nil
    /// Performs the play — the menu item was tapped. The argument is the
    /// UTF-16 offset the play starts from.
    var onPlayFromSelection: ((Int) -> Void)? = nil
    /// A TOKEN that asks the editor to take the keyboard. Bump it from
    /// SwiftUI (the "Edit" button does) and the text view becomes first
    /// responder on the next runloop turn, with the caret parked at the
    /// end of the note.
    ///
    /// Why a token and not a Bool: the OLD focus relay was a Bool that
    /// force-resigned on every re-render, which broke typing (one letter
    /// per tap) and destroyed long-press selections. A token only ever
    /// ADDS focus, on an explicit user action, and never takes it away.
    var focusRequest: Int = 0
    /// The editor took (or lost) the keyboard — SwiftUI uses this to make
    /// the nav-bar title field yield, so two fields never fight over the
    /// first responder.
    var onFocusChanged: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.isEditable = true
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.backgroundColor = .clear
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.smartDashesType = .no
        tv.smartQuotesType = .no
        tv.smartInsertDeleteType = .no
        tv.keyboardDismissMode = .interactive
        // No bounce in the editor either — the user asked for the note to feel
        // static once open, and the editor is the same document. Scrolling
        // still works; it just stops dead at the ends instead of drifting.
        tv.alwaysBounceVertical = false
        tv.bounces = false
        // Gutter inside the text container so text doesn't sit at the very
        // edge of the screen. lineFragmentPadding is the per-line horizontal
        // gutter (UIKit default is 5pt); textContainerInset is the outer
        // padding around the whole text area.
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        tv.textContainer.lineFragmentPadding = 5
        tv.adjustsFontForContentSizeCategory = true
        let font = Self.editorFont(scale: textScale)
        tv.font = font
        tv.text = text
        tv.isUserInteractionEnabled = true
        // NOTE: the old path registered "Play from selection" through the
        // PROCESS-WIDE `UIMenuController.shared.menuItems`. That was the
        // regression that killed Copy in the notes (v1.8.2): assigning the
        // shared controller's items REPLACES the built-in edit menu for every
        // text view in the app — the legacy contract is "your list IS the
        // menu", not "your list is ADDED to the menu" — so Cut/Copy/Paste/
        // Select All vanished from the editor AND from SwiftUI's selectable
        // preview, while Books (a WKWebView with WebKit's own edit menu)
        // was untouched. The modern hook below APPENDS to the system's
        // suggested actions instead, so the built-in items always survive.
        context.coordinator.lastSentText = text
        context.coordinator.lastAppliedFontSize = font.pointSize
        context.coordinator.lastFocusRequest = focusRequest
        if focusRequest > 0 {
            // The view is not in a window yet — the keyboard can only be
            // claimed once it is.
            context.coordinator.claimKeyboard(tv)
        }
        return tv
    }

    /// Editor font follows the reading-size setting scaled onto the system
    /// body size — matches MarkdownPreviewView so edit ↔ preview doesn't jump.
    static func editorFont(scale: CGFloat) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: .body).pointSize
        return UIFont.systemFont(ofSize: base * scale)
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        // The coordinator holds the CURRENT view: the edit-menu hook asks it
        // whether playback may start, and that answer depends on live state
        // (player state, caret) the coordinator cannot see on its own.
        context.coordinator.parent = self
        // Only push `text` into the UITextView when it DIFFERS from what we
        // last sent — overwriting the editor mid-keystroke resets the caret
        // and the first responder, which made the old TextEditor wrapper
        // fight SwiftUI. UITextView already tracks its own edits, so this
        // path fires only on programmatic changes (format-bar wrap, paste).
        if uiView.text != text, context.coordinator.lastSentText != text {
            // The SELECTION that goes with the new text is the one the
            // SWIFTUI side computed — the formatting bar knows where the
            // caret belongs after a wrap, the slash menu knows where the
            // inserted command ends. The text view's own range still points
            // into the OLD string: restoring it (what this did before) put
            // the caret at a stale offset, and the delegate reported that
            // stale range straight back, overwriting the bar's intent —
            // "I select a word, tap Bold, and the selection is gone".
            context.coordinator.applyText(
                text,
                selection: context.coordinator.wantedRange(in: text),
                to: uiView
            )
        }
        // A selection that changed on the SWIFTUI side WITHOUT a text change
        // (a caret move the editor has not seen yet) is pushed down too.
        // The text view's OWN selection always wins: `lastReportedSelection`
        // is what it last told us, so a user's long-press is never undone
        // by an unrelated re-render (a theme tick, a playback tick).
        if let wanted = selection, wanted != context.coordinator.lastReportedSelection {
            let range = context.coordinator.clamp(wanted, to: uiView.text)
            context.coordinator.applySelection(range, to: uiView)
        }
        // Only touch the font when the size actually changed — assigning the
        // font rebuilds text storage, drops typing attributes, and can kill
        // an active selection mid-gesture. The selection is kept across the
        // rebuild: a reading-size change must not throw away the passage
        // the user had selected.
        let wanted = Self.editorFont(scale: textScale)
        if wanted.pointSize != context.coordinator.lastAppliedFontSize {
            let kept = uiView.selectedRange
            uiView.font = wanted
            let length = (uiView.text as NSString).length
            let lower = min(kept.location, length)
            let upper = min(lower + kept.length, length)
            uiView.selectedRange = NSRange(location: lower, length: upper - lower)
            context.coordinator.lastAppliedFontSize = wanted.pointSize
        }
        // FOCUS is only ever ADDED, on an explicit request (the "Edit"
        // button). NEVER resign from here: a previous focus relay that
        // force-resigned whenever SwiftUI re-rendered broke typing (one
        // letter per tap) and destroyed long-press selections, because every
        // keystroke/selection change re-renders and re-entered updateUIView.
        if focusRequest != context.coordinator.lastFocusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            if focusRequest > 0 {
                context.coordinator.claimKeyboard(uiView)
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        /// The CURRENT view. `var` (not `let`) because `updateUIView` hands
        /// the fresh struct over — the closures below read live SwiftUI
        /// state, and a coordinator frozen on the first render would ask a
        /// question about a world that no longer exists.
        var parent: MarkdownEditorView
        /// Tracks the last value we pushed *into* UITextView from SwiftUI
        /// so we can skip redundant writes that would clobber the caret.
        var lastSentText: String = ""
        var lastAppliedFontSize: CGFloat = 0
        /// The selection the text view last reported. It is the tie-breaker
        /// between "the user moved the caret" and "SwiftUI asked for a
        /// selection": only a selection that DIFFERS from this one was
        /// requested from the outside and has to be pushed down.
        var lastReportedSelection: Range<Int>?
        /// The focus token we already honoured — a token that changed is the
        /// only thing that may claim the keyboard.
        var lastFocusRequest: Int = 0
        /// Set while a programmatic text/selection write is in flight. The
        /// write itself makes the text view report a selection (the range
        /// the OLD text had); those reports are noise and must not
        /// overwrite the selection SwiftUI just asked for.
        var isApplyingEdit = false

        init(_ parent: MarkdownEditorView) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            reportSelection(textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            reportSelection(textView)
            parent.onCaretMoved?()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onFocusChanged?(true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.onFocusChanged?(false)
        }

        private func reportSelection(_ textView: UITextView) {
            // A write we are making ourselves — the range it reports is the
            // OLD one and must not overwrite what SwiftUI asked for.
            guard !isApplyingEdit else { return }
            let utf16 = textView.selectedRange
            // A zero-length selection is still a caret position — report it
            // so the formatting bar can insert at the caret instead of
            // defaulting to end-of-text. Skip redundant assignments: each
            // binding write re-renders the editor + formatting bar.
            let range = utf16.lowerBound..<utf16.upperBound
            lastReportedSelection = range
            if parent.selection != range {
                parent.selection = range
            }
        }

        /// The range the SWIFTUI side wants, as a text-view range, clamped
        /// to the text it will be applied to.
        func wantedRange(in text: String) -> NSRange {
            guard let selection = parent.selection else {
                return NSRange(location: (text as NSString).length, length: 0)
            }
            return clamp(selection, to: text)
        }

        /// A selection range clamped to the text's length — a range that
        /// points past the end is what UIKit would reject (and what used to
        /// throw the caret to the wrong place).
        func clamp(_ selection: Range<Int>, to text: String) -> NSRange {
            let length = (text as NSString).length
            let lower = min(max(0, selection.lowerBound), length)
            let upper = min(max(lower, selection.upperBound), length)
            return NSRange(location: lower, length: upper - lower)
        }

        /// Write a new text into the text view together with the selection
        /// that goes with it. The selection is applied AFTER the text (the
        /// text write resets it) and the text view's own reports during the
        /// write are ignored.
        func applyText(_ newText: String, selection wanted: NSRange, to textView: UITextView) {
            isApplyingEdit = true
            textView.text = newText
            textView.selectedRange = wanted
            isApplyingEdit = false
            lastSentText = newText
            let range = wanted.lowerBound..<wanted.upperBound
            lastReportedSelection = range
            // Keep the SwiftUI side in step: a report that slipped through
            // during the write must not leave the formatting bar pointing
            // at a range that no longer exists.
            if parent.selection != range {
                parent.selection = range
            }
        }

        /// Apply a selection the SwiftUI side asked for.
        func applySelection(_ range: NSRange, to textView: UITextView) {
            isApplyingEdit = true
            textView.selectedRange = range
            isApplyingEdit = false
            let clamped = range.lowerBound..<range.upperBound
            lastReportedSelection = clamped
            // The range may have been clamped to the text's length — tell
            // the SwiftUI side, so the two never disagree about where the
            // caret is.
            if parent.selection != clamped {
                parent.selection = clamped
            }
        }

        /// Take the keyboard and park the caret at the end of the note.
        ///
        /// The editor is often created in the SAME transaction that switches
        /// the surface (preview → edit), so the view is not in a window yet
        /// when the request arrives — `becomeFirstResponder` on a view
        /// outside a window does nothing, and the user would have to tap
        /// into the text a second time. The request therefore waits for the
        /// window (a few runloop turns, then gives up).
        func claimKeyboard(_ textView: UITextView, attemptsLeft: Int = 6) {
            guard textView.window != nil else {
                if attemptsLeft > 0 {
                    DispatchQueue.main.async { [weak textView] in
                        guard let textView else { return }
                        self.claimKeyboard(textView, attemptsLeft: attemptsLeft - 1)
                    }
                }
                return
            }
            textView.becomeFirstResponder()
            // The caret goes to the END of the note: the editor is opened to
            // be written in, and the text the user was reading is above it.
            let end = NSRange(location: (textView.text as NSString).length, length: 0)
            textView.selectedRange = end
            textView.scrollRangeToVisible(end)
        }

        /// The modern edit-menu hook (iOS 16+): "Play from selection" is
        /// APPENDED to the menu the system suggests, so Cut / Copy / Paste /
        /// Select All / Look Up stay exactly where iOS puts them.
        ///
        /// The range handed over is the MENU'S OWN range — the loupe can
        /// move the selection after the editor last reported one, so the
        /// reported selection is not authoritative and the offset the play
        /// starts from must come from here.
        ///
        /// The item is ALWAYS in the menu, greyed out when it cannot run.
        /// It used to VANISH (a caret at offset 0, a short note, playback
        /// already running), and an item that appears and disappears reads
        /// as "the selection menu is broken" — the same lesson the ⋯ menu's
        /// "Play from caret" taught.
        ///
        /// The default menu is returned (rebuilt from the suggested actions)
        /// whenever the custom item cannot be offered at all. Returning
        /// `nil` was the other option, but rebuilding from
        /// `suggestedActions` is exactly what the system does by default
        /// AND cannot be misread as "suppress the menu" — the one failure
        /// mode this whole round exists to undo.
        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard let onPlay = parent.onPlayFromSelection else {
                return UIMenu(title: "", children: suggestedActions)
            }
            let playable = parent.canPlayFromSelection?(range.location) ?? false
            let action = UIAction(
                title: String(localized: "Play from selection"),
                image: UIImage(systemName: "play.circle"),
                attributes: playable ? [] : [.disabled]
            ) { _ in
                onPlay(range.location)
            }
            return UIMenu(title: "", children: suggestedActions + [action])
        }
    }
}
