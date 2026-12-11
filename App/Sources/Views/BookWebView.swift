import SwiftUI
import WebKit
import SpeechLogic

/// A passage the reader selected in a book's web surface.
///
/// The web page knows WHAT was selected and WHERE it sits; the native side
/// knows what the ENGINE will say. The two are joined by
/// `SelectionOffsetMapper`, which maps the selection's position inside its
/// block onto the same position in the chapter's speech text.
struct BookSelection: Sendable {
    /// The selected passage — what "Copy" puts on the pasteboard and the
    /// fallback search when the block cannot be located in the speech text.
    let selectedText: String
    /// The text of the block the selection sits in (the paragraph, list
    /// item or table cell the DOM put it in).
    let blockText: String
    /// The selection's start, as a UTF-16 offset into `blockText`.
    let blockOffset: Int
}

/// The book rendering surface (Plan B's "eyes"): ONE WKWebView per reader
/// presentation, everything served from a custom `bookscheme://` scheme so
/// the reader is fully offline. Three modes by format:
///
/// * EPUB (and the office normalizations) — the vendored epub.js in the
///   `shell/index.html` glue, fetching the book's archive.
/// * Headless documents stamped docRenderer "foliate" — the vendored
///   foliate-js engine (the Linux reader's viewer, Resources/foliatejs): the
///   `shell/foliate.html` shell fetches the book's ORIGINAL file and parses
///   it in the webview (mobi.js for the Mobipocket/Kindle family, fb2.js,
///   the RTF/HTML/txt builders). One page for the whole book; chapter turns
///   navigate in-renderer, which is why the chapter buttons land
///   immediately. Nothing is converted and the native side never pre-parses
///   for rendering.
/// * Headless documents stamped docRenderer "pages" (the pre-foliate
///   pipeline and the Swift-parse fallback) — NATIVE pages: the import
///   persisted the parse under the book's `doc/` directory, the scheme
///   handler serves each spine page (`cover`, `chapter-N`) as the top-level
///   document, and the injected reader script (nativeReaderScript) dresses
///   it and reports position — the Linux reader's exact pipeline.
///
/// All three speak the same bridge: native -> JS through evaluateJavaScript
/// on the webview handed to `onWebViewReady` (readerGoChapter / readerNext /
/// readerPrev / readerAppearance / …), JS -> native through the `reader`
/// message channel (relocated / toc / error / chromeTap / pageTurn). TTS
/// text extraction reuses the same chaptering (doc/ pages or the foliate
/// parse, whichever built the manifest).
struct BookWebView: UIViewRepresentable {
    let book: Book
    let startChapter: Int
    /// Full appearance state (theme, flow, typography, margins) — rides the
    /// shell URL so it applies at rendition creation.
    let appearance: ReaderAppearance
    /// epub.js CFI restored from the manifest — wins over `startChapter` when
    /// present so reopening lands mid-chapter, not at the chapter top (M20).
    let startCFI: String?
    /// (chapterIndex, fractionWithinChapter, totalChapters, cfi)
    var onRelocated: (Int, Double, Int, String?) -> Void
    var onTOC: ([BookTocEntry]) -> Void
    var onError: (String) -> Void
    /// The engine's report on the book it opened — title, author, section
    /// count and the book's own contents. For an engine-rendered book this
    /// is the truth about its chaptering (the manifest's rows can be stale
    /// or off by one), and the reader writes it back to the manifest.
    var onBook: ((String, String, Int, [BookTocEntry]) -> Void)? = nil
    /// A section's prose, as the engine rendered it (the TTS path).
    var onSectionText: ((Int, String) -> Void)? = nil
    /// Hands the live WKWebView to the parent so it can evaluate commands.
    var onWebViewReady: (WKWebView) -> Void
    /// Fired when the user taps the reading surface without hitting a link
    /// or a text selection. The tap is detected IN the page (reader.js):
    /// a WKWebView swallows SwiftUI gestures, so the reader's SwiftUI
    /// .onTapGesture never fired and a hidden title bar was unreachable.
    var onChromeTap: (() -> Void)? = nil
    /// Paginated-flow page-turn swipe, detected in the section iframe
    /// (reader.js) and relayed here. Payload is "next" | "prev".
    var onSwipe: ((String) -> Void)? = nil
    /// A chapter jump the webview could not carry out (the book was still
    /// opening, or the spine index does not exist). The reader corrects its
    /// own position instead of leaving the bar on a chapter the reader is
    /// not actually on.
    var onGoChapterFailed: ((Int, String) -> Void)? = nil
    /// The reader selected a passage and picked "Read from here" from the
    /// native menu the selection raised. The reader owns the playback (it
    /// knows the chapter and the book); the webview only reports WHAT was
    /// selected.
    var onReadFromHere: ((BookSelection) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    /// The contents rows a shell posted. The foliate shell resolves every
    /// row against the book's own href table (mobi.js decompresses KF8
    /// sections on demand, hence optional); the epub.js shell posts no
    /// spineIndex — nil keeps the manifest's rows authoritative there.
    ///
    /// The row's `#anchor` is split OFF the href into its own field, so
    /// every row — from the manifest or from an engine — carries it the
    /// same way, and the jump can land on the SECTION the row named
    /// instead of on the chapter's first page.
    static func tocEntries(_ items: [[String: Any]]) -> [BookTocEntry] {
        items.compactMap { item -> BookTocEntry? in
            guard let label = item["label"] as? String,
                  let href = item["href"] as? String else { return nil }
            let fragment = (item["fragment"] as? String)
                ?? EpubTocParser.fragment(of: href)
            return BookTocEntry(
                label: label,
                href: EpubTocParser.stripFragment(href),
                spineIndex: (item["spineIndex"] as? NSNumber)?.intValue,
                depth: (item["depth"] as? NSNumber)?.intValue,
                fragment: fragment
            )
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(context.coordinator, forURLScheme: "bookscheme")
        config.userContentController.add(context.coordinator, name: "reader")
        // The selection channel: the page reports what the reader selected,
        // the native side answers with a menu ("Read from here" + "Copy").
        config.userContentController.add(context.coordinator, name: "snsel")
        // The selection script runs in EVERY frame: the epub.js and foliate
        // readers render the book inside an IFRAME, and a top-frame-only
        // script would never see the selection at all.
        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.selectionScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: false
            )
        )
        // A NATIVE document book rendered by the OLD pages pipeline has no
        // epub.js shell and no foliate view: each chapter page is the
        // top-level document, and the reader script rides in as a user
        // script at document start — every page load of this webview (each
        // chapter turn is a navigation) gets it, exactly like the Linux
        // reader's injected `__sn` script. The foliate pipeline boots its
        // own shell page instead (the shell module is the reader script).
        if book.format.isDocument && !book.rendersWithFoliate {
            config.userContentController.addUserScript(
                WKUserScript(
                    source: Self.nativeReaderScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }

        let webView = WKWebView(frame: .zero, configuration: config)
        // Transparent so the page background (theme-controlled in reader.js)
        // is the only background — no white flash around themed pages.
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        context.coordinator.parent = self
        // The native selection menu. `UIEditMenuInteraction` (iOS 16+) is
        // the API that can present a menu ON DEMAND: the page reports a
        // selection, and the menu is raised over it.
        //
        // Why not the other two: `UIContextMenuInteraction` only answers a
        // long press the user made on its OWN view and has no way to
        // present a menu programmatically (`presentMenu(at:)` does not
        // exist on it), and the older `UIMenuController` writes to a
        // PROCESS-WIDE menu list — which is exactly what broke Copy in the
        // notes (see MarkdownEditorView).
        //
        // The menu is presented through a `UIEditMenuConfiguration` (the
        // source point + the arrow direction), and the delegate answers
        // with the menu for that configuration — see
        // `editMenuInteraction(_:menuFor:suggestedActions:)` below.
        //
        // The interaction lives on an ANCHOR — a clear view that does not
        // intercept touches — rather than on the webview itself. An
        // interaction attached to the webview would also answer the user's
        // own long presses, and a long press on a LINK must reach WebKit
        // (its link menu must survive). On a non-intercepting anchor the
        // interaction can only ever appear because WE present it, which is
        // exactly the one case the reader asks for.
        let anchor = UIView(frame: webView.bounds)
        anchor.isUserInteractionEnabled = false
        anchor.backgroundColor = .clear
        let selectionMenu = UIEditMenuInteraction(delegate: context.coordinator)
        anchor.addInteraction(selectionMenu)
        webView.addSubview(anchor)
        // The anchor is pinned to the webview, not sized from its frame: the
        // webview is born with a ZERO frame, and an autoresizing mask from
        // zero stays zero. The anchor's coordinate space is the webview's,
        // which is where the selection rect is converted to.
        anchor.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            anchor.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            anchor.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            anchor.topAnchor.constraint(equalTo: webView.topAnchor),
            anchor.bottomAnchor.constraint(equalTo: webView.bottomAnchor)
        ])
        context.coordinator.selectionMenu = selectionMenu
        context.coordinator.webView = webView

        if let url = Self.shellURL(book: book, chapter: startChapter, appearance: appearance, cfi: startCFI) {
            webView.load(URLRequest(url: url))
        }
        // Async: setting parent @State synchronously inside makeUIView would
        // trip SwiftUI's state-during-view-update guard.
        DispatchQueue.main.async { [onWebViewReady] in
            onWebViewReady(webView)
        }
        return webView
    }

    /// Nothing to refresh: reading position and appearance flow into the
    /// webview through evaluateJavaScript commands, not through view updates.
    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    /// The shell page + query-encoded book path. The EPUB is served under
    /// the SAME shell origin (bookscheme://shell/book/…) because a fetch
    /// across two custom-scheme hosts is cross-origin between opaque
    /// origins and WebKit blocks it ("TypeError: Load failed" — the first
    /// device build's failure).
    ///
    /// A NATIVE document book has no shell page: the spine's own page IS the
    /// document (`bookscheme://book/<uuid>/cover` or `…/chapter-N`), dressed
    /// by the injected reader script. The query carries the position (the
    /// spine index to report, the scroll fraction to restore) and the
    /// appearance — chapter turns navigate with the same query, updated.
    /// There is no CFI: the native resume position is the chapter's scroll
    /// fraction, read from the book's manifest (the reader persists it on
    /// every jump and throttled mid-chapter).
    static func shellURL(book: Book, chapter: Int, appearance: ReaderAppearance, cfi: String?) -> URL? {
        if book.rendersWithFoliate {
            // The foliate shell: ONE page for the whole book — the vendored
            // foliate-js parses the ORIGINAL file (fetched under the shell
            // origin, same cross-origin rule as the epub shell) and the view
            // navigates sections in-renderer. The resume target rides as
            // chapter + fraction (the manifest's persistence shape) with the
            // CFI as the better key when it is a real foliate CFI; the
            // pre-foliate `doc@…` pseudo-CFIs are not foliate CFIs and the
            // shell falls back to chapter + fraction for them.
            var items = appearance.queryItems
            items.append(URLQueryItem(name: "mode", value: "reader"))
            items.append(URLQueryItem(
                name: "src",
                value: "/book/\(book.id.uuidString)/original.\(book.format.fileExtension)"
            ))
            items.append(URLQueryItem(
                name: "format",
                value: book.format.fileExtension
            ))
            items.append(URLQueryItem(name: "chapter", value: String(max(0, chapter))))
            if let cfi, !cfi.isEmpty {
                items.append(URLQueryItem(name: "cfi", value: cfi))
            } else if let fraction = book.position?.chapterFraction, fraction > 0 {
                items.append(URLQueryItem(name: "fraction", value: String(fraction)))
            }
            var components = URLComponents(string: "bookscheme://shell/foliate.html")
            components?.queryItems = items
            return components?.url
        }
        if book.format.isDocument {
            let spine = book.spine ?? []
            guard !spine.isEmpty else { return nil }
            let clamped = min(max(0, chapter), spine.count - 1)
            var items = appearance.queryItems
            items.append(URLQueryItem(name: "chapter", value: String(clamped)))
            items.append(URLQueryItem(name: "total", value: String(spine.count)))
            items.append(URLQueryItem(
                name: "fraction",
                value: String(book.position?.chapterFraction ?? 0)
            ))
            var components = URLComponents(
                string: "bookscheme://book/\(book.id.uuidString)/\(spine[clamped])"
            )
            components?.queryItems = items
            return components?.url
        }
        var components = URLComponents(string: "bookscheme://shell/index.html")
        var items = appearance.queryItems
        items.append(URLQueryItem(name: "bookPath", value: "/book/\(book.id.uuidString)/original.epub"))
        items.append(URLQueryItem(name: "chapter", value: String(chapter)))
        if let cfi, !cfi.isEmpty {
            items.append(URLQueryItem(name: "cfi", value: cfi))
        }
        components?.queryItems = items
        return components?.url
    }

    // MARK: - Coordinator: scheme handler + message bridge

    final class Coordinator: NSObject, WKURLSchemeHandler, WKScriptMessageHandler, UIEditMenuInteractionDelegate {
        var parent: BookWebView?
        /// Scheme tasks currently being served. `stop` removes the task, and
        /// every didReceive/didFinish/didFail below checks membership first —
        /// calling into a stopped task raises NSException, which is exactly
        /// what happened when the reader closed mid-load of a big book.
        ///
        /// Synchronized: mutated on `start`/`stop` (main) AND read on ioQueue
        /// (isLive) — the old unsynchronized Set was a data race (TSan crash).
        private var liveTasks = Set<ObjectIdentifier>()
        private let liveTasksLock = NSLock()
        /// File reads run off the main thread; deliveries hop back to main.
        private let ioQueue = DispatchQueue(label: "com.speechnotes.bookscheme", qos: .userInitiated)
        /// The native selection menu's interaction. Weak — the anchor owns
        /// it (UIKit retains the interactions attached to a view).
        weak var selectionMenu: UIEditMenuInteraction?
        /// The webview this coordinator drives — the menu is anchored in it.
        weak var webView: WKWebView?
        /// The passage the last selection reported — what the native menu
        /// offers ("Read from here" / "Copy").
        private var pendingSelection: BookSelection?
        /// Where that selection sits, in the interaction's view — the menu's
        /// arrow points at this rect.
        private var menuTargetRect: CGRect = .null

        /// What the page reported, unpacked on the callback's thread: the
        /// selection itself plus the rect it sits at (viewport-relative).
        /// Sendable, because it crosses into the main actor to present the
        /// menu. The rect rides as four numbers, not a `CGRect`, so the
        /// payload stays a plain Sendable value type.
        private struct SelectionPayload: Sendable {
            let selection: BookSelection
            let rectX: Double?
            let rectY: Double?
            let rectWidth: Double?
            let rectHeight: Double?
        }

        // Classes get no memberwise init — one must be explicit.
        init(parent: BookWebView?) {
            self.parent = parent
        }

        // MARK: WKURLSchemeHandler

        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            guard let url = urlSchemeTask.request.url, let parent else {
                urlSchemeTask.didFailWithError(URLError(.badURL))
                return
            }
            let taskID = ObjectIdentifier(urlSchemeTask)
            liveTasksLock.lock()
            liveTasks.insert(taskID)
            liveTasksLock.unlock()
            ioQueue.async { [weak self] in
                self?.serve(url: url, task: urlSchemeTask, taskID: taskID)
            }
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
            // The serve loop checks liveTasks between chunks and bails —
            // delivering data to a stopped task is an NSException.
            let id = ObjectIdentifier(urlSchemeTask)
            liveTasksLock.lock()
            liveTasks.remove(id)
            liveTasksLock.unlock()
        }

        private func isLive(_ taskID: ObjectIdentifier) -> Bool {
            liveTasksLock.lock()
            defer { liveTasksLock.unlock() }
            return liveTasks.contains(taskID)
        }

        /// Streams the resolved route in bounded chunks. All task deliveries
        /// happen on the main thread (where `start` arrived) and only while
        /// the task is still live.
        private func serve(url: URL, task: WKURLSchemeTask, taskID: ObjectIdentifier) {
            enum Source {
                case data(Data, String)
                case stream(FileHandle, Int64, String)
            }
            let source: Source
            do {
                switch url.host {
                case "shell":
                    let path = url.path.isEmpty || url.path == "/" ? "/index.html" : url.path
                    if path.hasPrefix("/book/") {
                        let (handle, size) = try Self.openBookFile(path: path)
                        source = .stream(handle, size, "application/epub+zip")
                    } else {
                        let name = String(path.dropFirst())
                        guard let (resourceData, mime) = Self.bundleResource(name) else {
                            throw URLError(.fileDoesNotExist)
                        }
                        source = .data(resourceData, mime)
                    }
                case "book":
                    // Path is /<UUID>/original.epub (an epub.js book's
                    // archive) or /<UUID>/<virtualName> — a NATIVE document
                    // book's spine page ("cover", "chapter-N") or one of the
                    // images its pages reference ("img/<file>"). Served only
                    // from that book's own directory; a name that is not one
                    // of the parse's shapes, or that climbs out of doc/, is
                    // a 404, not a guess.
                    let parts = url.path.split(separator: "/")
                    guard parts.count >= 2,
                          let bookID = UUID(uuidString: String(parts[0])) else {
                        throw URLError(.badURL)
                    }
                    if parts.count == 2, parts[1] == "original.epub" {
                        let fileURL = BooksStore.bookDirectory(bookID).appendingPathComponent("original.epub")
                        let handle = try FileHandle(forReadingFrom: fileURL)
                        let size = Int64(try handle.seekToEnd())
                        try handle.seek(toOffset: 0)
                        source = .stream(handle, size, "application/epub+zip")
                    } else {
                        let virtualName = parts[1...].joined(separator: "/")
                        guard let fileURL = BooksStore.documentFileURL(bookID, virtualName: virtualName),
                              let mime = BooksStore.documentMime(forVirtualName: virtualName) else {
                            throw URLError(.fileDoesNotExist)
                        }
                        let handle = try FileHandle(forReadingFrom: fileURL)
                        let size = Int64(try handle.seekToEnd())
                        try handle.seek(toOffset: 0)
                        source = .stream(handle, size, mime)
                    }
                default:
                    throw URLError(.unsupportedURL)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard self?.isLive(taskID) == true else { return }
                    self?.liveTasksLock.lock()
                    self?.liveTasks.remove(taskID)
                    self?.liveTasksLock.unlock()
                    task.didFailWithError(error)
                }
                return
            }

            switch source {
            case .data(let data, let mime):
                let response = Self.httpResponse(url: url, data: data, mime: mime)
                DispatchQueue.main.async { [weak self] in
                    guard self?.isLive(taskID) == true else { return }
                    self?.liveTasksLock.lock()
                    self?.liveTasks.remove(taskID)
                    self?.liveTasksLock.unlock()
                    task.didReceive(response)
                    task.didReceive(data)
                    task.didFinish()
                }
            case .stream(let handle, let size, let mime):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": mime,
                        "Access-Control-Allow-Origin": "*",
                        "Content-Length": String(size),
                    ]
                ) ?? URLResponse(url: url, mimeType: mime, expectedContentLength: Int(size), textEncodingName: nil)
                DispatchQueue.main.async { [weak self] in
                    guard self?.isLive(taskID) == true else {
                        handle.closeFile()
                        return
                    }
                    task.didReceive(response)
                }
                let chunkSize = 1 << 18 // 256 KB
                var offset: Int64 = 0
                var failed = false
                while offset < size {
                    guard isLive(taskID) else {
                        handle.closeFile()
                        return
                    }
                    handle.seek(toFileOffset: UInt64(offset))
                    let chunk = handle.readData(ofLength: chunkSize)
                    if chunk.isEmpty {
                        failed = true
                        break
                    }
                    // Deliver on main — but NOT with .sync, which serializes IO
                    // against the main thread and deadlocks if main ever blocks
                    // on ioQueue. Async delivery; the next chunk read waits for
                    // this delivery to land (in-order guarantee from WebKit).
                    DispatchQueue.main.async { [weak self] in
                        guard self?.isLive(taskID) == true else { return }
                        task.didReceive(chunk)
                    }
                    offset += Int64(chunk.count)
                }
                handle.closeFile()
                DispatchQueue.main.async { [weak self] in
                    guard self?.isLive(taskID) == true else { return }
                    self?.liveTasksLock.lock()
                    self?.liveTasks.remove(taskID)
                    self?.liveTasksLock.unlock()
                    if failed {
                        task.didFailWithError(URLError(.cannotOpenFile))
                    } else {
                        task.didFinish()
                    }
                }
            }
        }

        /// Opens the book archive of a /book/<uuid>/original.<ext> path —
        /// only ever from that book's own directory, and only a name the
        /// manifest format can own (the epub.js shell's original.epub, or
        /// a headless document's original.<ext> the foliate shell fetches).
        /// Returns the handle and its byte size; the caller streams it (no
        /// whole-file RAM copy — a 50 MB book used to be fully materialized
        /// here).
        private static func openBookFile(path: String) throws -> (FileHandle, Int64) {
            let parts = path.split(separator: "/")
            guard parts.count == 3, parts[0] == "book",
                  let id = UUID(uuidString: String(parts[1])) else {
                throw URLError(.badURL)
            }
            let name = String(parts[2])
            let ext = (name as NSString).pathExtension.lowercased()
            let allowed = Set(["epub"]).union(BookFormat.documentExtensions)
            guard !ext.isEmpty, name == "original.\(ext)", allowed.contains(ext) else {
                throw URLError(.fileDoesNotExist)
            }
            let url = BooksStore.bookDirectory(id).appendingPathComponent(name)
            let handle = try FileHandle(forReadingFrom: url)
            let size = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
            return (handle, Int64(size))
        }

        /// HTTP-flavoured response so fetch/XHR see status + CORS headers
        /// (plain URLResponse carries neither).
        private static func httpResponse(url: URL, data: Data, mime: String) -> URLResponse {
            let headers = [
                "Content-Type": mime,
                "Access-Control-Allow-Origin": "*",
                "Content-Length": String(data.count),
            ]
            return HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            ) ?? URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
        }

        private static func bundleResource(_ name: String) -> (Data, String)? {
            // The shared engine-asset table (epub.js shell + foliate-js
            // engine) — see FoliateAssets for the allow-list and the
            // inline-module splice.
            FoliateAssets.serve(name)
        }

        // MARK: WKScriptMessageHandler ("reader" + "snsel" channels)

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "snsel" {
                handleSelectionMessage(message)
                return
            }
            guard message.name == "reader",
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            Task { @MainActor [weak self] in
                self?.handleMessage(type: type, body: body)
            }
        }

        /// The reader selected a passage: raise the native menu at the
        /// selection ("Read from here" + "Copy").
        ///
        /// WebKit's own callout was suppressed in the page (the script calls
        /// `preventDefault` on the `contextmenu` event when there is a live
        /// selection), so the native menu is the ONLY menu on screen — which
        /// is why it has to carry Copy itself. The page has a second trigger
        /// (its own press detector, for a WebKit that does not dispatch
        /// `contextmenu` for a text press): a report that comes from it
        /// could not suppress anything, and this presentation then lands on
        /// top of WebKit's callout. Same menu, either way.
        ///
        /// The rect rides in the TOP window's viewport — a frame placed
        /// itself before reporting (see `selectionScript`).
        ///
        /// The message is unpacked HERE, on the callback's own thread, into
        /// a Sendable payload: the `WKScriptMessage` itself is not
        /// Sendable, and it must not travel into the main-actor hop that
        /// presents the menu.
        private func handleSelectionMessage(_ message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let selectedText = body["selectedText"] as? String ?? ""
            guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let rect = body["rect"] as? [String: Any]
            let payload = SelectionPayload(
                selection: BookSelection(
                    selectedText: selectedText,
                    blockText: body["blockText"] as? String ?? "",
                    blockOffset: (body["blockOffset"] as? NSNumber)?.intValue ?? 0
                ),
                rectX: (rect?["x"] as? NSNumber)?.doubleValue,
                rectY: (rect?["y"] as? NSNumber)?.doubleValue,
                rectWidth: (rect?["w"] as? NSNumber)?.doubleValue,
                rectHeight: (rect?["h"] as? NSNumber)?.doubleValue
            )
            Task { @MainActor [weak self] in
                self?.presentSelection(payload)
            }
        }

        @MainActor private func presentSelection(_ payload: SelectionPayload) {
            pendingSelection = payload.selection
            guard let x = payload.rectX, let y = payload.rectY else {
                // No rect in the report: the menu still goes up, in the
                // middle of the page. A menu in the wrong place beats no
                // menu — and NO menu is what the reader saw when the
                // report lost its rect.
                presentSelectionMenu(at: .null)
                return
            }
            let size = CGSize(
                width: payload.rectWidth ?? 1,
                height: payload.rectHeight ?? 1
            )
            presentSelectionMenu(at: CGRect(x: x, y: y, width: size.width, height: size.height))
        }

        /// Presents the native menu over the selection.
        ///
        /// The page reports a rect in the TOP window's viewport, in CSS
        /// pixels; the webview's scroll view holds CONTENT coordinates in
        /// points, so the rect is scaled by the scroll view's zoom, moved by
        /// the scroll offset and the safe-area inset, and converted into the
        /// webview's own space (the anchor the interaction lives on covers
        /// the webview, so its coordinates are the webview's). The zoom is 1
        /// on every shell (each opens at initial-scale=1) — it is here so a
        /// pinch does not send the arrow to the wrong end of the page.
        ///
        /// The menu is raised through a `UIEditMenuConfiguration` — the
        /// interaction has no `presentMenu(at:)`; `presentEditMenu(with:)`
        /// takes the configuration, and the delegate is then asked for the
        /// menu (the source point is in the interaction's view).
        @MainActor private func presentSelectionMenu(at rect: CGRect) {
            guard let webView else { return }
            let scrollView = webView.scrollView
            let inset = scrollView.adjustedContentInset
            let zoom = scrollView.zoomScale
            let targetRect: CGRect
            if rect.isNull || rect.isEmpty {
                // No usable rect: the menu points at the middle of the
                // page rather than not going up at all.
                let bounds = webView.bounds
                targetRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
            } else {
                let scaled = CGRect(
                    x: rect.minX * zoom,
                    y: rect.minY * zoom,
                    width: rect.width * zoom,
                    height: rect.height * zoom
                )
                let contentPoint = CGPoint(
                    x: scaled.minX + scrollView.contentOffset.x + inset.left,
                    y: scaled.minY + scrollView.contentOffset.y + inset.top
                )
                let origin = scrollView.convert(contentPoint, to: webView)
                targetRect = CGRect(origin: origin, size: scaled.size)
            }
            menuTargetRect = targetRect
            let configuration = UIEditMenuConfiguration(
                identifier: nil,
                sourcePoint: CGPoint(x: targetRect.midX, y: targetRect.midY)
            )
            selectionMenu?.presentEditMenu(with: configuration)
        }

        // MARK: UIEditMenuInteractionDelegate (the native selection menu)

        /// The menu at the selection.
        ///
        /// UIKit's own suggestions for a webview selection are usually
        /// EMPTY (UIKit cannot see a selection that lives inside the web
        /// content), and the page's WebKit callout is suppressed — so this
        /// menu has to carry Copy itself. Any suggested action that is
        /// already a Copy is dropped, so the menu never shows two of them.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            menuFor configuration: UIEditMenuConfiguration,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            // The menu is ALWAYS offered, and "Read from here" is ALWAYS
            // in it. The old code returned nil without a pending
            // selection — so the menu (and the item) appeared and
            // disappeared with the selection, and the reader was left
            // with WebKit's own callout, which has no "Read from here"
            // at all. A menu item that vanishes reads as "the selection
            // is broken"; the note editor's menu solved the same problem
            // by keeping the item and GREYING it when there is nothing
            // to act on.
            let selection = pendingSelection
            // `UIMenuElement.title` is NONNULL (a plain String, not an
            // optional) — `UIMenu`'s own title is the nullable one.
            let extras = suggestedActions.filter {
                !$0.title.localizedCaseInsensitiveContains("copy")
            }
            return UIMenu(title: "", children: extras + [
                UIAction(
                    title: String(localized: "Read from here"),
                    image: UIImage(systemName: "play.circle"),
                    attributes: selection == nil ? [.disabled] : []
                ) { [weak self] _ in
                    guard let self, let selection, let parent = self.parent else { return }
                    parent.onReadFromHere?(selection)
                },
                UIAction(
                    title: String(localized: "Copy"),
                    image: UIImage(systemName: "doc.on.doc"),
                    attributes: selection == nil ? [.disabled] : []
                ) { _ in
                    guard let selection else { return }
                    UIPasteboard.general.string = selection.selectedText
                }
            ])
        }

        /// Where the menu points: the selection's own rect in the
        /// interaction's view, so the arrow lands on the selected passage
        /// and not on the middle of the screen. `CGRect.null` (the default
        /// before a selection) tells UIKit to use its own centred rect.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            targetRectFor configuration: UIEditMenuConfiguration
        ) -> CGRect {
            menuTargetRect
        }

        /// The menu is gone: the selection it described is stale, and a
        /// later menu must not offer it again.
        func editMenuInteraction(
            _ interaction: UIEditMenuInteraction,
            willDismissMenuFor configuration: UIEditMenuConfiguration,
            animator: UIEditMenuInteractionAnimating
        ) {
            pendingSelection = nil
            menuTargetRect = .null
        }

        @MainActor private func handleMessage(type: String, body: [String: Any]) {
            guard let parent else { return }
            switch type {
            case "relocated":
                let index = (body["index"] as? NSNumber)?.intValue ?? 0
                let fraction = (body["fraction"] as? NSNumber)?.doubleValue ?? 0
                let total = (body["total"] as? NSNumber)?.intValue ?? 0
                let cfi = body["cfi"] as? String
                parent.onRelocated(index, fraction, total, cfi)
            case "toc":
                guard let items = body["items"] as? [[String: Any]] else { return }
                parent.onTOC(BookWebView.tocEntries(items))
            case "error":
                parent.onError(body["message"] as? String ?? "Unknown reader error")
            case "book":
                // The engine's report on the book it opened: its identity,
                // its chaptering and its own contents. For an
                // engine-rendered book this is the truth — the manifest's
                // rows can be stale or off by one.
                let sectionCount = (body["sectionCount"] as? NSNumber)?.intValue ?? 0
                let title = body["title"] as? String ?? ""
                let author = body["author"] as? String ?? ""
                let items = body["toc"] as? [[String: Any]] ?? []
                parent.onBook?(title, author, sectionCount, BookWebView.tocEntries(items))
            case "text":
                // A section's prose — the TTS path. The engine reports the
                // text of every section it renders, so the voice reads
                // exactly what the page shows.
                let index = (body["index"] as? NSNumber)?.intValue ?? 0
                let text = body["text"] as? String ?? ""
                parent.onSectionText?(index, text)
            case "chromeTap":
                parent.onChromeTap?()
            case "pageTurn":
                // Tap zones and swipes (both detected in the iframe) funnel
                // into the same next/prev action the old "swipe" message
                // drove.
                parent.onSwipe?(body["dir"] as? String ?? "next")
            case "swipe":
                parent.onSwipe?(body["dir"] as? String ?? "next")
            case "goChapterFailed":
                let index = (body["index"] as? NSNumber)?.intValue ?? 0
                parent.onGoChapterFailed?(index, body["reason"] as? String ?? "unknown")
            default:
                break
            }
        }
    }
}

// MARK: - Native document reader script

extension BookWebView {
    /// The reader script for NATIVE document books, injected at document
    /// start into every page the webview loads (each chapter IS a page —
    /// there is no epub.js shell). It is the iOS cut of the Linux reader's
    /// injected `__sn` script (sn-ui/src/epubview.rs VIEWER_SCRIPT), retargeted
    /// to speak the epub.js shell's bridge so `BookReaderView` drives both
    /// readers with the same commands and hears the same messages:
    ///
    /// * commands — `readerGoChapter(n)`, `readerNext/Prev`,
    ///   `readerAppearance({...})`, `readerAutoScroll(on, speed)`,
    ///   `readerAutoScrollSpeed(s)`, `readerGoToHref`, `readerDestroy`;
    /// * messages — `relocated {index, fraction, total}`, `chromeTap`.
    ///
    /// Appearance is the epub.js shell's own palette (reader.js THEMES —
    /// the same colors `BookReaderView.pageColor` bleeds behind the chrome),
    /// laid out calibre-style: the margins as padding on the document
    /// element, the base size on it too so the pages' em sizes scale, and
    /// paginated flow as CSS columns over the viewport (the Linux reader's
    /// exact mechanism, resize-drift re-land included).
    ///
    /// The one deliberate difference in the messages: a native page has no
    /// CFI, but the app's mid-chapter persistence keys on the CFI CHANGING
    /// (BookReaderView.scheduleCFIPersist). So the scroll fraction rides AS
    /// one — `doc@0.42` — inert on restore (the shell URL restores from the
    /// `fraction` query item, not the CFI) and real only to that throttle.
    static let nativeReaderScript: String = #"""
    (function () {
      if (window.__snNative) { return; }
      window.__snNative = true;

      // The generated chapter pages carry no viewport meta — without one
      // WebKit scales and the safe-area env() values are zero, so the
      // paginated page's last lines would park under the floating
      // transport. Injected once, at document start.
      if (!document.querySelector('meta[name="viewport"]')) {
        var meta = document.createElement('meta');
        meta.setAttribute('name', 'viewport');
        meta.setAttribute('content', 'width=device-width, initial-scale=1, viewport-fit=cover');
        (document.head || document.documentElement).appendChild(meta);
      }

      var params = new URLSearchParams(location.search);
      var STATE = {
        theme: params.get("theme") || "light",
        fontSize: parseInt(params.get("fontSize") || "100", 10),
        flow: params.get("flow") || "scrolled",
        font: params.get("font") || "book",
        lineHeight: parseFloat(params.get("lineHeight") || "1.6"),
        paraSpacing: parseFloat(params.get("paraSpacing") || "0"),
        letterSpacing: parseFloat(params.get("letterSpacing") || "0"),
        padding: parseInt(params.get("padding") || "16", 10),
        respectStyles: params.get("respectStyles") === "1",
        tapTurn: params.get("tapTurn") !== "0",
        swipeTurn: params.get("swipeTurn") !== "0",
        tapInverted: params.get("tapInv") === "1",
        chapter: parseInt(params.get("chapter") || "0", 10),
        total: parseInt(params.get("total") || "0", 10)
      };

      // --- spine addressing -------------------------------------------------
      // This page IS one spine item: "cover" (ordinal -1) or "chapter-K"
      // (ordinal K). The book's offset between ordinals and spine indexes is
      // constant, so a turn issued from any page can name every other one.
      //
      // The page's path is /<book-uuid>/<spine-name> — the scheme handler
      // serves the spine under the book's own directory and refuses
      // anything else, so a jump must keep the book prefix and replace only
      // the LAST segment. (A jump to "/chapter-K" dropped the uuid and the
      // handler answered badURL — every chapter turn died there.)
      var ordinal;
      var segments = location.pathname.replace(/^\/+/, "").split("/");
      var spineName = segments.length ? segments[segments.length - 1] : "";
      var bookPrefix = segments.length > 1
        ? "/" + segments.slice(0, -1).join("/") + "/"
        : "/";
      if (spineName === "cover") {
        ordinal = -1;
      } else {
        var match = /^chapter-(\d+)$/.exec(spineName);
        ordinal = match ? parseInt(match[1], 10) : STATE.chapter;
      }
      var ordinalOffset = STATE.chapter - ordinal;

      function navigateTo(index) {
        if (STATE.total > 0) { index = Math.max(0, Math.min(STATE.total - 1, index)); }
        if (index === STATE.chapter) { return; }
        STATE.chapter = index;
        var nextOrdinal = index - ordinalOffset;
        var query = new URLSearchParams(location.search);
        query.set("chapter", String(index));
        query.delete("fraction"); // a jump starts the new page at its top
        location.href = bookPrefix + (nextOrdinal < 0 ? "cover" : "chapter-" + nextOrdinal)
          + "?" + query.toString();
      }

      // --- position reporting ------------------------------------------------
      function post(msg) {
        try { webkit.messageHandlers.reader.postMessage(msg); } catch (e) {}
      }
      function scrollMax() {
        var de = document.documentElement;
        if (STATE.flow === "paginated") {
          return Math.max(0, (de.scrollWidth || 0) - (window.innerWidth || 0));
        }
        return Math.max(0, (de.scrollHeight || 0) - (window.innerHeight || 0));
      }
      function scrollPos() {
        return STATE.flow === "paginated" ? (window.scrollX || 0) : (window.scrollY || 0);
      }
      function report() {
        var max = scrollMax();
        var fraction = max > 4 ? Math.min(Math.max(scrollPos() / max, 0), 1) : 0;
        // The fraction rides as the pseudo-CFI — see the extension comment.
        post({
          type: "relocated",
          index: STATE.chapter,
          fraction: fraction,
          total: STATE.total,
          cfi: "doc@" + fraction.toFixed(4)
        });
      }
      var scrollTimer = null;
      window.addEventListener("scroll", function () {
        if (scrollTimer) { return; }
        scrollTimer = setTimeout(function () {
          scrollTimer = null;
          report();
        }, 120);
      }, true);

      // --- appearance ---------------------------------------------------------
      // The epub.js shell's exact palette (reader.js THEMES/FONTS) so the
      // reader's pageColor bleed and the page read as one continuous sheet.
      var THEMES = {
        light: { background: "#ffffff", color: "#1a1a1a" },
        sepia: { background: "#f6efe2", color: "#3b3128" },
        dark: { background: "#121212", color: "#d8d4cf" },
        trueBlack: { background: "#000000", color: "#c9c9c9" },
        eink: { background: "#ffffff", color: "#000000" }
      };
      var FONTS = {
        serif: 'Georgia, "Iowan Old Style", "Palatino", serif',
        sans: '-apple-system, "Helvetica Neue", Arial, sans-serif',
        mono: '"SF Mono", Menlo, Consolas, monospace'
      };
      var styleEl = null;
      function applyAppearance() {
        var colors = THEMES[STATE.theme] || THEMES.light;
        var de = document.documentElement;
        // The page canvas is the theme's only background (the webview itself
        // is transparent — the reader's pageColor bleeds reads as the page).
        de.style.backgroundColor = colors.background;
        de.style.color = colors.color;
        if (document.body) {
          document.body.style.backgroundColor = "transparent";
          document.body.style.color = colors.color;
        }
        var css = [];
        if (STATE.flow === "paginated") {
          // The Linux reader's columns: one viewport-wide column per page,
          // the scroller horizontal. The shell stops ABOVE the bottom
          // safe-area inset so the page's last lines stay clear of the
          // floating transport — the epub.js shell's applyPadding rule.
          css.push("html{padding:0 !important;height:100% !important;overflow-x:auto !important;overflow-y:hidden !important;box-sizing:border-box !important;}");
          css.push("body{height:calc(100% - env(safe-area-inset-bottom)) !important;column-width:100vw !important;column-gap:0 !important;column-fill:auto !important;overflow:visible !important;}");
        } else {
          // Margins around the book: padding on the document element, the
          // way the Linux reader lays its margins (scrolled flow insets
          // itself through native scrolling — the scroll insets keep the
          // last lines above the chrome).
          css.push("html{padding:" + STATE.padding + "px !important;box-sizing:border-box !important;}");
        }
        if (!STATE.respectStyles) {
          // The base size sits on the document element so the pages' own em
          // sizes scale with it (calibre's mechanism). The reader's percent
          // maps onto epub.js's 16px base.
          css.push("html{font-size:" + Math.round(16 * STATE.fontSize / 100) + "px !important;}");
          if (FONTS[STATE.font]) { css.push("body{font-family:" + FONTS[STATE.font] + " !important;}"); }
          css.push("body{line-height:" + STATE.lineHeight + " !important;}");
          if (STATE.letterSpacing > 0) { css.push("body{letter-spacing:" + STATE.letterSpacing + "px !important;}"); }
          if (STATE.paraSpacing > 0) { css.push("body p{margin-bottom:" + STATE.paraSpacing + "em !important;}"); }
        }
        // Converted books carry wide tables that clip at the page edge —
        // the epub.js shell's responsive-table treatment (reader.js
        // injectTablePanning): a table pans horizontally inside the page.
        // The generated pages carry no competing CSS, so no !important.
        css.push("table{display:block;width:fit-content;max-width:100%;overflow-x:auto;-webkit-overflow-scrolling:touch;}");
        css.push("table table{display:table;width:auto;max-width:none;overflow:visible;}");
        if (!styleEl) {
          styleEl = document.createElement("style");
          (document.head || de).appendChild(styleEl);
        }
        styleEl.textContent = css.join("\n");
      }

      // --- restore + report once laid out -------------------------------------
      // The fraction of this chapter the reader was last looking at (the
      // shell URL's "fraction" item — a jump navigates without it and lands
      // at the top).
      var restoredFraction = parseFloat(params.get("fraction") || "0");
      if (!isFinite(restoredFraction) || restoredFraction < 0) { restoredFraction = 0; }
      function land() {
        var max = scrollMax();
        if (!(restoredFraction > 0) || max <= 4) { report(); return; }
        var pos = restoredFraction * max;
        if (STATE.flow === "paginated") { window.scrollTo(pos, 0); }
        else { window.scrollTo(0, pos); }
        report();
      }
      applyAppearance();
      setTimeout(land, 60);
      window.addEventListener("load", function () {
        setTimeout(function () {
          // Image loads shift the scrollable height after the first landing —
          // re-land on the same fraction, but only if the reader has not
          // already scrolled somewhere of their own.
          var max = scrollMax();
          if (!(restoredFraction > 0) || max <= 4 || scrollPos() > 4) { report(); return; }
          var pos = restoredFraction * max;
          if (STATE.flow === "paginated") { window.scrollTo(pos, 0); }
          else { window.scrollTo(0, pos); }
          report();
        }, 120);
      });

      // A resize (rotation, chrome show/hide, the rail's collapse) re-zooms
      // nothing here but the columns re-flow — re-land on the page the
      // reader stood on, the Linux reader's resize-drift fix. A paged book's
      // page IS a column of the OLD width, so the pre-burst width is kept
      // until the burst of resize events settles: overwriting it per event
      // (as this used to do) makes oldVw the NEW width and the re-land
      // pages away from where the reader stood.
      var lastVw = window.innerWidth || 0;
      var resizeTimer = null;
      window.addEventListener("resize", function () {
        if (STATE.flow !== "paginated") { lastVw = window.innerWidth || 0; return; }
        if (resizeTimer) { clearTimeout(resizeTimer); }
        resizeTimer = setTimeout(function () {
          resizeTimer = null;
          var oldVw = lastVw || window.innerWidth || 1;
          var vw = window.innerWidth || 1;
          lastVw = vw;
          var page = Math.floor((window.scrollX || 0) / oldVw);
          var max = Math.max(0, document.documentElement.scrollWidth - vw);
          var x = Math.min(max, Math.max(0, page * vw));
          if (Math.abs((window.scrollX || 0) - x) > 1) { window.scrollTo(x, 0); }
        }, 80);
      });

      // --- paginated turns ------------------------------------------------------
      // One turn = one viewport of columns, clamped; crossing the chapter's
      // edge navigates to the neighbour page (the boundary epub.js crosses
      // on its own).
      function turn(delta) {
        if (STATE.flow !== "paginated") { return; }
        var vw = window.innerWidth || 1;
        var max = scrollMax();
        var x = scrollPos() + delta * vw;
        if (x > max + 2) { navigateTo(STATE.chapter + 1); return; }
        if (x < -2) { navigateTo(STATE.chapter - 1); return; }
        window.scrollTo(x, 0);
      }

      // --- links ----------------------------------------------------------------
      // The parse passes the book's own anchors through untouched, and a
      // dangling relative href would navigate this TOP-LEVEL page onto a
      // bookscheme 404 and blank it. Same policy as the Linux reader's
      // navigation handler: in-page fragments load, the desktop schemes
      // (http/https/mailto) load, everything else is refused.
      document.addEventListener("click", function (event) {
        var a = event.target && event.target.closest ? event.target.closest("a") : null;
        if (!a) { return; }
        var href = a.getAttribute("href") || "";
        if (href.charAt(0) === "#") { return; }
        var lower = href.toLowerCase();
        if (lower.indexOf("http://") === 0 || lower.indexOf("https://") === 0
          || lower.indexOf("mailto:") === 0) { return; }
        event.preventDefault();
      }, true);

      // --- gestures (the document IS the page — no iframe relay) ---------------
      // Taps on links and live text selections stay out of the chrome
      // toggle; in paginated flow the left/right thirds turn pages and the
      // middle toggles chrome (the epub shell's Anx layout).
      document.addEventListener("click", function (event) {
        var node = event.target;
        while (node && node !== document) {
          if (node.tagName === "A") { return; }
          node = node.parentElement;
        }
        var sel = document.getSelection && document.getSelection();
        if (sel && !sel.isCollapsed && String(sel).length > 0) { return; }
        if (STATE.flow === "paginated" && STATE.tapTurn) {
          var width = (document.documentElement && document.documentElement.clientWidth)
            || (document.body && document.body.clientWidth) || 0;
          if (width > 0) {
            var x = event.clientX;
            var leftZone = x < width / 3;
            var rightZone = x > (width * 2) / 3;
            if (leftZone || rightZone) {
              turn((STATE.tapInverted ? leftZone : rightZone) ? 1 : -1);
              return;
            }
          }
        }
        post({ type: "chromeTap" });
      }, false);

      var touch = { x: 0, y: 0, t: 0, onTable: false };
      function touchStartsOnTable(node) {
        while (node && node !== document) {
          if (node.tagName === "TABLE") { return true; }
          node = node.parentElement;
        }
        return false;
      }
      document.addEventListener("touchstart", function (event) {
        var t = event.changedTouches[0];
        if (t) {
          touch.x = t.clientX; touch.y = t.clientY; touch.t = Date.now();
          touch.onTable = touchStartsOnTable(t.target);
        }
      }, { passive: true });
      document.addEventListener("touchend", function (event) {
        if (STATE.flow !== "paginated") { return; }
        if (touch.onTable) { return; }
        if (!STATE.swipeTurn) { return; }
        var t = event.changedTouches[0];
        if (!t) { return; }
        var dx = t.clientX - touch.x;
        var dy = t.clientY - touch.y;
        if (Date.now() - touch.t > 600) { return; }
        if (Math.abs(dx) < 60 || Math.abs(dy) > 50) { return; }
        var sel = document.getSelection && document.getSelection();
        if (sel && !sel.isCollapsed && String(sel).length > 0) { return; }
        turn(dx < 0 ? 1 : -1);
      }, { passive: true });

      // --- auto-scroll (scrolled flow) --------------------------------------------
      // The epub.js shell's hands-free loop: rAF-driven scroll; at a
      // chapter's bottom it navigates to the next spine item and keeps
      // rolling (the dwell guard keeps tiny chapters from fast-forwarding).
      var AUTO = { on: false, speed: 40, last: 0, raf: 0, lastAdvance: 0 };
      function autoAdvance() {
        var now = performance.now();
        if (now - AUTO.lastAdvance < 800) { return; }
        AUTO.lastAdvance = now;
        if (STATE.total > 0 && STATE.chapter >= STATE.total - 1) { stopAutoScroll(); return; }
        AUTO.last = 0;
        navigateTo(STATE.chapter + 1);
      }
      function autoScrollFrame(ts) {
        if (!AUTO.on) { return; }
        if (AUTO.last) {
          var dt = Math.min((ts - AUTO.last) / 1000, 0.1);
          var max = scrollMax();
          if (max <= 4 || scrollPos() >= max - 2) {
            autoAdvance();
          } else {
            window.scrollTo(0, scrollPos() + AUTO.speed * dt);
          }
        }
        AUTO.last = ts;
        AUTO.raf = requestAnimationFrame(autoScrollFrame);
      }
      function stopAutoScroll() {
        AUTO.on = false;
        if (AUTO.raf) { cancelAnimationFrame(AUTO.raf); }
        AUTO.raf = 0;
        AUTO.last = 0;
      }

      // --- native -> reader commands (evaluateJavaScript) ------------------------
      window.readerGoChapter = function (index, fragment) {
        // A page is already loaded, so the command always runs; an
        // out-of-range index clamps into the book and the relocation the
        // navigation reports corrects the app's bar.
        //
        // The anchor is ignored here: this pipeline renders PRE-PARSED
        // chapter pages, so there is no document in the page to scroll to
        // an anchor inside.
        navigateTo(index);
      };
      window.readerGoToHref = function (href) {
        // Native TOC rows carry spine indexes, so this is a defensive
        // fallback only: a "chapter-K" href resolves through the same
        // ordinal offset every other navigation uses.
        var m = /^chapter-(\d+)$/.exec(String(href || "").split("#")[0]);
        if (m) { navigateTo(parseInt(m[1], 10) + ordinalOffset); }
      };
      window.readerNext = function () { turn(1); };
      window.readerPrev = function () { turn(-1); };
      window.readerAppearance = function (json) {
        if (!json) { return; }
        var a = typeof json === "string" ? JSON.parse(json) : json;
        if (a.theme) { STATE.theme = a.theme; }
        if (typeof a.fontSize === "number") { STATE.fontSize = a.fontSize; }
        if (a.font) { STATE.font = a.font; }
        if (typeof a.lineHeight === "number") { STATE.lineHeight = a.lineHeight; }
        if (typeof a.paraSpacing === "number") { STATE.paraSpacing = a.paraSpacing; }
        if (typeof a.letterSpacing === "number") { STATE.letterSpacing = a.letterSpacing; }
        if (typeof a.margin === "number") { STATE.padding = a.margin; }
        if (typeof a.respectStyles === "boolean") { STATE.respectStyles = a.respectStyles; }
        if (typeof a.tapTurn === "boolean") { STATE.tapTurn = a.tapTurn; }
        if (typeof a.swipeTurn === "boolean") { STATE.swipeTurn = a.swipeTurn; }
        if (typeof a.tapInverted === "boolean") { STATE.tapInverted = a.tapInverted; }
        applyAppearance();
        report();
      };
      window.readerFontSize = function (pct) {
        if (typeof pct === "number") { STATE.fontSize = pct; applyAppearance(); }
      };
      window.readerTheme = function (mode) {
        if (mode) { STATE.theme = mode; applyAppearance(); }
      };
      window.readerAutoScroll = function (on, speed) {
        if (typeof speed === "number" && speed > 0) { AUTO.speed = speed; }
        if (STATE.flow === "paginated") { return; }
        if (on && !AUTO.on) {
          AUTO.on = true;
          AUTO.last = 0;
          AUTO.raf = requestAnimationFrame(autoScrollFrame);
        } else if (!on && AUTO.on) {
          stopAutoScroll();
        }
      };
      window.readerAutoScrollSpeed = function (speed) {
        if (typeof speed === "number" && speed > 0) { AUTO.speed = speed; }
      };
      window.readerDestroy = function () {
        stopAutoScroll();
      };
    })();
    """#
}

// MARK: - Selection script

extension BookWebView {
    /// The selection script: a small, pipeline-agnostic listener that
    /// reports what the reader selected so the native side can offer
    /// "Read from here" and "Copy" at the selection.
    ///
    /// It is injected at DOCUMENT END into EVERY frame (`forMainFrameOnly:
    /// false`) because the epub.js and foliate readers render the book
    /// inside an IFRAME — a top-frame-only script would never see the
    /// selection at all. No vendored shell is touched: the script rides
    /// beside them, so all three pipelines get the feature at once. The
    /// script has its own harness — `Scripts/test-book-selection-script.js`
    /// extracts it from this literal, so a change here is a change there.
    ///
    /// WHERE the menu goes is the script's other half. A frame reports a
    /// rect in ITS OWN viewport and the menu is anchored in the webview, so
    /// every frame places itself in the top window's viewport before it
    /// reports: through its `frameElement` chain when the parent's DOM is
    /// reachable (both shells' frames are), otherwise by asking the parent.
    /// The top window used to carry no responder at all, so a section's
    /// request was answered by nobody and its menu went up at the top of
    /// the page — in every format that renders in a shell. The script says
    /// how each frame is placed now.
    ///
    /// WebKit's own callout is suppressed ONLY when there is a live text
    /// selection: the native menu replaces it (and carries Copy itself, so
    /// copying still works). A long-press on a LINK is left alone — the
    /// link menu (open in Safari, copy link) must survive.
    ///
    /// WHAT is reported: the selected text, the text of the block the
    /// selection sits in, the selection's offset inside that block, and the
    /// selection's rect. The block is what makes "read from here" possible:
    /// it is the unit the engine reads as one paragraph, so the offset can
    /// be mapped onto the chapter's speech text.
    static let selectionScript: String = #"""
    (function () {
      if (window.__snSelection) { return; }
      window.__snSelection = true;

      var CHANNEL = 'snsel';

      // How long a frame whose parent is out of reach waits for the relay
      // before it reports anyway, at a zero offset.
      var RELAY_TIMEOUT_MS = 150;
      var MAX_FRAME_DEPTH = 32;
      // The press detector, further down.
      var PRESS_MS = 450;
      var PRESS_SLOP_PX = 12;
      // The window in which a selection that is still forming is looked
      // for. It used to close after ~750 ms, which is too short on a slow
      // device: the selection arrived AFTER the watch had given up, the
      // reader got WebKit's own callout, and that callout has no "Read
      // from here" in it. The window now runs to ~4.7 s.
      var PRESS_SETTLE_STEPS = [0, 60, 150, 300, 500, 800, 1200, 1700];
      // The whole watch window — the sum of the steps above, and the hard
      // bound on the look-again loop. The harness reads it off the script
      // so a change here moves with the test.
      var PRESS_SETTLE_WINDOW_MS = 4710;
      var PRESS_IGNORED_TAGS = {
        A: 1, IMG: 1, SVG: 1, VIDEO: 1, AUDIO: 1, INPUT: 1, TEXTAREA: 1, BUTTON: 1
      };
      // Two triggers can see one selection (the contextmenu event and the
      // press detector): it is reported once.
      var DUPLICATE_WINDOW_MS = 400;

      function postToNative(payload) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[CHANNEL]) {
            window.webkit.messageHandlers[CHANNEL].postMessage(payload);
          }
        } catch (e) {}
      }

      // --- where this frame sits in the top window ---------------------------
      // The native menu is anchored in the webview, so a rect the page
      // reports is no use until it is expressed in the TOP window's
      // viewport. The same script runs in every frame, and each frame finds
      // its place by the first of three ways that works:
      //
      //  1. the SAME-ORIGIN chain, through window.frameElement. It is null
      //     in a cross-origin frame and in the top window; anywhere else it
      //     is the iframe element itself, even when that element sits
      //     inside an open shadow root — as foliate's section iframes do
      //     (paginator.js: an iframe in the paginator's shadow root, inside
      //     the view's). foliate's frames are srcdoc / blob with
      //     sandbox="allow-same-origin allow-scripts", and the epub.js shell
      //     scripts its section frames directly (reader.js attachGestures),
      //     so BOTH shells' frames answer here — synchronously, with no
      //     message at all.
      //  2. the RELAY: a cross-origin frame asks its parent, the parent
      //     finds the iframe by window identity and answers with the frame's
      //     map. The responder is installed in EVERY window, the top one
      //     included. It used to be installed only in a window that HAS a
      //     parent — but both shells are the top document and their section
      //     frames are its direct children, so no section's request was
      //     ever answered and every menu went up at a zero offset, the top
      //     of the page. The lookup walks OPEN shadow roots for the frame
      //     that is both cross-origin and nested in one.
      //  3. nothing answers: the frame still reports, at a zero offset, once
      //     the timeout is up. A menu in the wrong place beats no menu.
      //
      // A "map" is the step from one window's viewport into the top
      // window's: top.x = map.x + rect.x * map.sx. It carries a scale
      // because an iframe can be transformed (fixed-layout epubs scale
      // theirs), and it starts inside the iframe's border, because that is
      // where the frame's viewport starts.
      function identityMap() { return { x: 0, y: 0, sx: 1, sy: 1 }; }

      // The map from a frame's viewport into its PARENT's: the iframe's box.
      function frameMap(element) {
        var r = element.getBoundingClientRect();
        var sx = element.offsetWidth > 0 ? r.width / element.offsetWidth : 1;
        var sy = element.offsetHeight > 0 ? r.height / element.offsetHeight : 1;
        return {
          x: r.left + element.clientLeft * sx,
          y: r.top + element.clientTop * sy,
          sx: sx,
          sy: sy
        };
      }

      // `outer` after `inner`: first inner (into the parent), then outer
      // (that parent into the top window).
      function composeMaps(outer, inner) {
        return {
          x: outer.x + inner.x * outer.sx,
          y: outer.y + inner.y * outer.sy,
          sx: inner.sx * outer.sx,
          sy: inner.sy * outer.sy
        };
      }

      // Way 1. Every step up must be reachable: one cross-origin boundary
      // anywhere and the chain is no use.
      function chainedMap() {
        var steps = [];
        var win = window;
        var parent = null;
        for (var depth = 0; depth < MAX_FRAME_DEPTH; depth++) {
          parent = win.parent;
          if (!parent || parent === win) { break; }
          var element = null;
          try { element = win.frameElement; } catch (e) { element = null; }
          if (!element) { return null; }
          steps.push(frameMap(element));
          win = parent;
        }
        if (!parent || parent !== win) { return null; }
        // Collected going up, so they are composed top-down: the outermost
        // step first.
        var map = identityMap();
        for (var i = steps.length - 1; i >= 0; i--) {
          map = composeMaps(map, steps[i]);
        }
        return map;
      }

      // A frame asks its parent for its own map (way 2). One request is in
      // flight per window; every caller waiting on it is answered together.
      var relayWaiters = [];
      var relayInFlight = false;

      function settleRelay(map) {
        relayInFlight = false;
        var waiters = relayWaiters;
        relayWaiters = [];
        for (var i = 0; i < waiters.length; i++) { waiters[i](map); }
      }

      // This window's own map, handed to `done` — at once when the chain
      // works, after the round trip when it does not.
      function ownMap(done) {
        var chained = chainedMap();
        if (chained) { done(chained); return; }
        relayWaiters.push(done);
        if (relayInFlight) { return; }
        relayInFlight = true;
        try { window.parent.postMessage({ snSel: 'frame-request' }, '*'); } catch (e) {}
        setTimeout(function () {
          if (relayInFlight) { settleRelay(identityMap()); }
        }, RELAY_TIMEOUT_MS);
      }

      window.addEventListener('message', function (event) {
        var data = event.data;
        if (!data || typeof data !== 'object') { return; }
        if (data.snSel === 'frame-reply') {
          // Only our own parent may place us, and only while we asked.
          if (!relayInFlight || event.source !== window.parent) { return; }
          var sx = Number(data.sx);
          var sy = Number(data.sy);
          settleRelay({
            x: Number(data.x) || 0,
            y: Number(data.y) || 0,
            sx: sx > 0 ? sx : 1,
            sy: sy > 0 ? sy : 1
          });
        } else if (data.snSel === 'frame-request') {
          answerFrameRequest(event.source);
        }
      });

      // The iframe whose window is `source`, anywhere under `root` — its
      // light DOM first, then every OPEN shadow root beneath it. Closed
      // roots read as null and stay closed.
      function findFrameIn(root, source) {
        var frames = root.querySelectorAll('iframe');
        for (var i = 0; i < frames.length; i++) {
          // Identity only — no cross-origin property access.
          if (frames[i].contentWindow === source) { return frames[i]; }
        }
        var all = root.querySelectorAll('*');
        for (var j = 0; j < all.length; j++) {
          var shadow = all[j].shadowRoot;
          if (shadow) {
            var hit = findFrameIn(shadow, source);
            if (hit) { return hit; }
          }
        }
        return null;
      }

      // The responder. Installed in every window, so a shell that is the
      // top document answers its own sections.
      function answerFrameRequest(source) {
        if (!source) { return; }
        var element = null;
        // A same-origin child hands over its own element, shadow roots and
        // all. A cross-origin one reads as null, and identity has to do.
        try { element = source.frameElement; } catch (e) { element = null; }
        if (!element) { element = findFrameIn(document, source); }
        if (!element) { return; }
        ownMap(function (own) {
          var map = composeMaps(own, frameMap(element));
          try {
            source.postMessage(
              { snSel: 'frame-reply', x: map.x, y: map.y, sx: map.sx, sy: map.sy }, '*');
          } catch (e) {}
        });
      }

      // --- the block ----------------------------------------------------------
      // The nearest block-level ancestor of the selection.
      function blockOf(node) {
        var n = node;
        while (n && n.nodeType === 3) { n = n.parentNode; }
        while (n && n.nodeType === 1) {
          var tag = n.tagName ? n.tagName.toLowerCase() : '';
          if (tag === 'p' || tag === 'div' || tag === 'li' || tag === 'blockquote'
              || tag === 'h1' || tag === 'h2' || tag === 'h3' || tag === 'h4'
              || tag === 'h5' || tag === 'h6' || tag === 'td' || tag === 'th'
              || tag === 'pre' || tag === 'section' || tag === 'article') {
            return n;
          }
          n = n.parentNode;
        }
        return null;
      }

      function elementOf(node) {
        var n = node;
        // A selection's containers and an event's target can be text nodes.
        while (n && n.nodeType === 3) { n = n.parentNode; }
        return n && n.nodeType === 1 ? n : null;
      }

      function insideLink(node) {
        var n = elementOf(node);
        while (n) {
          if (n.tagName && n.tagName.toLowerCase() === 'a') { return true; }
          n = n.parentNode;
        }
        return false;
      }

      // A name for the current selection — its text and where it sits — so
      // two triggers can tell one selection from two.
      function selectionKey() {
        var sel = liveSelection();
        if (!sel) { return ''; }
        var rect = sel.getRangeAt(0).getBoundingClientRect();
        return String(sel) + '|' + Math.round(rect.left) + ',' + Math.round(rect.top);
      }

      function liveSelection() {
        var sel = window.getSelection ? window.getSelection() : null;
        if (!sel || sel.isCollapsed || sel.rangeCount === 0) { return null; }
        var text = String(sel);
        if (!text || !text.trim()) { return null; }
        return sel;
      }

      var lastReportedKey = '';
      var lastReportedAt = 0;

      // Whether a point sits inside the selection — with a margin, so a
      // finger on the last line of a paragraph still counts as "on it".
      function pointInRect(px, py, rect, margin) {
        return px >= rect.left - margin && px <= rect.right + margin
            && py >= rect.top - margin && py <= rect.bottom + margin;
      }

      // Reports the live selection. `skipKey` names a selection to leave
      // alone — the one that already existed when the press began (the
      // press detector below). `point` is where the finger went down, and
      // it makes the SAME selection reportable again: a second long press
      // on a passage that is already selected is a deliberate request, and
      // skipping it is what made the menu show up only the FIRST time on
      // a passage. Returns whether the selection is ours to answer for —
      // also when the other trigger reported it a moment ago.
      function reportSelection(skipKey, point) {
        var sel = liveSelection();
        if (!sel) { return false; }
        var range = sel.getRangeAt(0);
        // A link's own menu (open in Safari, copy link) must survive.
        if (insideLink(range.startContainer)) { return false; }
        var text = String(sel);
        var rect = range.getBoundingClientRect();
        var key = text + '|' + Math.round(rect.left) + ',' + Math.round(rect.top);
        if (skipKey && key === skipKey) {
          // The same selection as before. It is still reported when the
          // finger went down ON it.
          var onIt = point && pointInRect(point.x, point.y, rect, 24);
          if (!onIt) { return false; }
        }
        var now = Date.now();
        if (key === lastReportedKey && now - lastReportedAt < DUPLICATE_WINDOW_MS) { return true; }
        lastReportedKey = key;
        lastReportedAt = now;

        var block = blockOf(range.startContainer);
        var blockText = '';
        var blockOffset = 0;
        if (block) {
          blockText = block.textContent || '';
          try {
            var pre = range.cloneRange();
            pre.selectNodeContents(block);
            pre.setEnd(range.startContainer, range.startOffset);
            blockOffset = String(pre).length;
          } catch (e) {
            blockOffset = 0;
          }
        }
        ownMap(function (map) {
          postToNative({
            selectedText: text,
            blockText: blockText,
            blockOffset: blockOffset,
            rect: {
              x: map.x + rect.left * map.sx,
              y: map.y + rect.top * map.sy,
              w: rect.width * map.sx,
              h: rect.height * map.sy
            }
          });
        });
        return true;
      }

      // Looks again for a selection over the next few ticks. Two cases need
      // it: a contextmenu event that arrives BEFORE the long press has made
      // its selection, and the press detector, which fires before the
      // system's own long press does.
      var watchTimer = null;

      function watchForSelection(skipKey, point) {
        if (watchTimer) { clearTimeout(watchTimer); }
        var steps = PRESS_SETTLE_STEPS.slice();
        var spent = 0;
        (function step() {
          if (!steps.length) { watchTimer = null; return; }
          var delay = steps.shift();
          spent += delay;
          watchTimer = setTimeout(function () {
            watchTimer = null;
            if (reportSelection(skipKey, point)) { return; }
            if (spent >= PRESS_SETTLE_WINDOW_MS) { watchTimer = null; return; }
            step();
          }, delay);
        })();
      }

      // --- trigger 1: the contextmenu event ----------------------------------
      // WebKit dispatches it for a long press, and preventDefault() is what
      // keeps its own callout off the screen — so the native menu is the
      // only one, which is why that menu carries Copy.
      document.addEventListener('contextmenu', function (event) {
        // The press landed on a link: its menu survives, whatever is
        // selected elsewhere on the page.
        if (insideLink(event.target)) { return; }
        if (reportSelection('', null)) {
          event.preventDefault();
          return;
        }
        // No selection yet — it may be a beat behind the event.
        watchForSelection('', null);
      }, true);

      // --- trigger 2: the press itself ----------------------------------------
      // Whether iOS WebKit dispatches contextmenu for a TEXT long press
      // inside a sandboxed frame has never been watched on a device. If it
      // does not, trigger 1 never fires and the feature is dead in every
      // web-rendered format. So the press is watched directly: a touch held
      // still for PRESS_MS starts the same look-again loop, and a selection
      // that appears inside it is reported exactly as trigger 1 would have.
      // When both triggers see the selection the duplicate window keeps it
      // to one report.
      //
      // Passive listeners only: nothing here can hold a touch up, so page
      // turns, scrolling and the shells' own gestures are untouched.
      //
      // Only a selection that is NEW in this press is reported: one that
      // already existed when the finger went down is left alone, so a
      // finger rested on a page that still carries an old selection raises
      // nothing.
      var press = null;

      function endPress() {
        if (press && press.timer) { clearTimeout(press.timer); }
        press = null;
      }

      document.addEventListener('touchstart', function (event) {
        var down = event.touches ? event.touches.length : 1;
        endPress();
        // Two fingers are a pinch, never a press on a word.
        if (down > 1) { return; }
        var t = event.changedTouches && event.changedTouches[0];
        var target = elementOf(event.target);
        // In or on a link, a picture, a control: its own long press. (SVG
        // reports its tag in lower case, hence the case folding.)
        if (!t || !target || insideLink(target)
            || PRESS_IGNORED_TAGS[target.tagName.toUpperCase()]) { return; }
        var p = { x: t.clientX, y: t.clientY, moved: false, timer: null, skipKey: selectionKey() };
        press = p;
        p.timer = setTimeout(function () {
          p.timer = null;
          if (press !== p || p.moved) { return; }
          watchForSelection(p.skipKey, { x: p.x, y: p.y });
        }, PRESS_MS);
      }, { passive: true });

      // --- trigger 3: the selection itself -------------------------------------
      // A selection that appears WHILE a press is being held is reported the
      // moment it exists, instead of on the next tick of the watch. The
      // watch polls; this is the event that says "it is ready now", and it
      // is what makes the menu appear the same way on a fast phone and on
      // a slow one (LiveContainer), where the selection can take a while
      // to settle.
      //
      // A MOVED press is not a press: dragging the handles (or a drag
      // select) must not raise the menu on every selection change.
      document.addEventListener('selectionchange', function () {
        var p = press;
        if (!p || p.moved) { return; }
        reportSelection(p.skipKey, { x: p.x, y: p.y });
      });

      document.addEventListener('touchmove', function (event) {
        var p = press;
        if (!p || p.moved) { return; }
        var t = event.changedTouches && event.changedTouches[0];
        if (!t) { return; }
        if (Math.abs(t.clientX - p.x) > PRESS_SLOP_PX
            || Math.abs(t.clientY - p.y) > PRESS_SLOP_PX) {
          p.moved = true;
          if (p.timer) { clearTimeout(p.timer); p.timer = null; }
        }
      }, { passive: true });

      document.addEventListener('touchend', function (event) {
        // Every finger is up. A press that ended before PRESS_MS was a tap
        // or a swipe; one that lasted past it has already started its watch.
        if (!event.touches || event.touches.length === 0) { endPress(); }
      }, { passive: true });

      // touchcancel is deliberately NOT the end of a press: WebKit sends it
      // when the system takes a touch over — at the long press itself. A
      // cancelled scroll has already moved, and a cancelled pinch already
      // has a second finger.
    })();
    """#
}
