import Foundation
import CryptoKit
import SpeechLogic

/// Disk-backed cache for images the markdown preview downloads from the
/// internet (`https://…` targets typed or pasted into note bodies).
///
/// Until now those bytes lived only in the in-memory NSCache and vanished on
/// relaunch; this store persists them under `Caches/remote-images/` so the
/// Storage tab can enumerate them as a browsable gallery and the preview can
/// re-render without a re-fetch. A `<hash>.url` sidecar keeps the source URL
/// (the filename is a hash of it, which can't be reversed).
///
/// Lives in Caches/, so iOS may purge it under disk pressure — a purged image
/// simply re-downloads the next time its note renders. Static-function style
/// mirrors NoteImageStore.
enum RemoteImageStore {
    struct Entry: Identifiable {
        /// Source URL (recovered from the sidecar; falls back to the file path).
        let url: URL
        /// Cached bytes on disk.
        let fileURL: URL
        let bytes: Int64
        var id: String { url.absoluteString }
    }

    private static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("remote-images", isDirectory: true)
    }

    // MARK: - Paths

    /// Deterministic cache path for a remote URL: `<sha256(url)>.<ext>`.
    static func fileURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hash).\(sanitisedExtension(from: url))")
    }

    private static func sanitisedExtension(from url: URL) -> String {
        let raw = url.pathExtension.lowercased()
        let allowed: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp", "tiff"]
        return allowed.contains(raw) ? raw : "img"
    }

    private static func sidecarURL(for fileURL: URL) -> URL {
        fileURL.deletingPathExtension().appendingPathExtension("url")
    }

    // MARK: - Read / write

    /// Cached bytes for a remote URL, or nil when not cached yet.
    static func loadData(for url: URL) -> Data? {
        try? Data(contentsOf: fileURL(for: url))
    }

    /// Persists downloaded bytes (and the source-URL sidecar) for next launch.
    static func store(_ data: Data, for url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = fileURL(for: url)
        try? data.write(to: target, options: .atomic)
        try? Data(url.absoluteString.utf8).write(to: sidecarURL(for: target), options: .atomic)
    }

    // MARK: - Enumeration (Storage gallery)

    /// Every cached remote image: source URL, disk path, size. Image bytes
    /// only — `.url` sidecars are excluded from counts and footprints.
    static func allEntries() -> [Entry] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return [] }
        return files.compactMap { file -> Entry? in
            guard file.pathExtension.lowercased() != "url" else { return nil }
            let bytes = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            let source = (try? String(contentsOf: sidecarURL(for: file), encoding: .utf8))
                .flatMap(URL.init(string:))
            return Entry(url: source ?? file, fileURL: file, bytes: bytes)
        }
        .sorted { $0.url.absoluteString < $1.url.absoluteString }
    }

    static func totalFootprint() -> Int64 {
        allEntries().reduce(0) { $0 + $1.bytes }
    }

    // MARK: - Deletion

    static func remove(_ entry: Entry) {
        try? FileManager.default.removeItem(at: entry.fileURL)
        try? FileManager.default.removeItem(at: sidecarURL(for: entry.fileURL))
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Note index (which note references which cached image)
    //
    // The cache is keyed by URL hash — it says nothing about ownership. The
    // index (index.json, note UUID → URL strings) is what lets Storage delete
    // ONE note's cached images, and what lets the recycle bin's purge take
    // a note's web images with it (user request: images a note downloaded
    // should not outlive the note in the bin). URLs still referenced by
    // another note are kept.

    private static let lock = NSLock()

    private static var indexURL: URL {
        directory.appendingPathComponent("index.json")
    }

    private static func loadIndex() -> [String: Set<String>] {
        guard let data = try? Data(contentsOf: indexURL),
              let raw = try? JSONDecoder().decode([String: Set<String>].self, from: data) else { return [:] }
        return raw
    }

    private static func saveIndex(_ index: [String: Set<String>]) {
        try? fmCreateDirectory()
        if let data = try? JSONEncoder().encode(index) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    private static func fmCreateDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Records that `noteId`'s markdown references `urls`. Called from the
    /// preview's cache refresh (off-main). Merge semantics; writes only on
    /// change.
    static func record(urls: [URL], noteId: UUID) {
        guard !urls.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var index = loadIndex()
        let key = noteId.uuidString
        let set = Set(urls.map(\.absoluteString))
        if (index[key] ?? []).isSuperset(of: set) { return }
        index[key, default: []].formUnion(set)
        saveIndex(index)
    }

    /// Notes with recorded images → their URL strings. Stale entries (notes
    /// already purged before the index existed) are filtered by the caller.
    static func indexedNotes() -> [String: Set<String>] {
        lock.lock()
        defer { lock.unlock() }
        return loadIndex()
    }

    /// Deletes every cached web image ONLY this note references, drops the
    /// note's index entry, and returns the bytes freed. Shared URLs (another
    /// note references them too) survive, as does their index record.
    @discardableResult
    static func removeImages(for noteId: UUID) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        var index = loadIndex()
        guard let strings = index.removeValue(forKey: noteId.uuidString) else { return 0 }
        var referencedElsewhere: Set<String> = []
        for (_, urls) in index { referencedElsewhere.formUnion(urls) }
        var freed: Int64 = 0
        for string in strings where !referencedElsewhere.contains(string) {
            // flexibleURL, not URL(string:): the index holds whatever the
            // PREVIEW parsed, and a target that only parsed after
            // percent-encoding has to decode back through the same path or
            // the hash misses and the bytes are never freed.
            guard let url = flexibleURL(string) else { continue }
            let file = fileURL(for: url)
            let bytes = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            freed += bytes
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: sidecarURL(for: file))
        }
        saveIndex(index)
        return freed
    }

    /// Every remote (web) image URL a markdown body references — the same
    /// extraction the preview uses, so the index and the prefetch see exactly
    /// what will render. Local `speechnotes://` targets are excluded.
    ///
    /// Plain http is excluded by default (the ordinary "image typed into a
    /// note" path stays https-only); the IMPORT path passes
    /// `allowHTTP: true`, because a publisher's own page may still serve
    /// its images over http and the note would otherwise show a broken
    /// image forever.
    static func remoteImageURLs(in markdown: String, allowHTTP: Bool = false) -> [URL] {
        var out: [URL] = []
        func collect(_ target: String) {
            guard NoteImageStore.parseLocalTarget(target) == nil,
                  let url = flexibleURL(target, allowHTTP: allowHTTP),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || (allowHTTP && scheme == "http") else { return }
            out.append(url)
        }
        for block in MarkdownText.blocks(markdown) {
            switch block {
            case .image(_, let url):
                collect(url)
            case .paragraph(_, let spans):
                for url in spans.compactMap(\.imageURL) {
                    collect(url)
                }
            default: break
            }
        }
        return out
    }

    // MARK: - Fetching

    /// URL construction tolerant of what users actually paste. `URL(string:)`
    /// is strict — one raw space or an unencoded non-ASCII path character
    /// makes it nil, and the image silently degraded to a photo glyph.
    ///
    /// The fallback encodes ONLY the characters a paste can leave raw, using a
    /// set that does NOT include the URL's structural delimiters. Encoding
    /// with `.urlQueryAllowed` (the obvious choice) leaves `? & + ; = : @ $`
    /// unescaped, which is what makes it wrong here: in `https://x/a b&c.jpg`
    /// the space gets encoded but the raw `&` still parses as a query
    /// separator, so the server sees `b` as a parameter and 404s. Encoding
    /// them instead means the whole `a/b?c` string hydrates as a path and the
    /// query round-trips intact.
    ///
    /// A well-formed string is returned untouched (the fallback only runs
    /// when the strict parse failed).
    static func flexibleURL(_ string: String, allowHTTP: Bool = false) -> URL? {
        let allowed: Set<String> = allowHTTP ? ["http", "https"] : ["https"]
        if let url = URL(string: string), allowed.contains(url.scheme?.lowercased() ?? "") {
            return url
        }
        guard let encoded = string.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        guard let url = URL(string: encoded), allowed.contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    /// Hard cap on one remote image download. A note can name any URL —
    /// without a cap, `URLSession` buffers the whole response in RAM and a
    /// multi-gigabyte target in a note body killed the app by jetsam.
    static let maxImageBytes = 25 * 1024 * 1024

    /// The user agent the import path sends with an image request.
    ///
    /// WHY it matters: a publisher's CDN answers a request that does not
    /// look like a browser (and carries no referer) with 403 — the note
    /// arrived full of broken-image glyphs. The same mobile-Safari agent
    /// the article fetch uses is what a page's own images expect.
    static let mobileSafariUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// Fetches `url` with a hard byte cap, streaming: the read aborts as
    /// soon as the cap is crossed (or immediately, for free, when the
    /// server's declared Content-Length exceeds it). https only by default —
    /// plain http never worked here (ATS blocks it), so accepting the scheme
    /// only produced silent failures. A truncated or errored stream
    /// returns nil — never a partial image worth storing.
    ///
    /// `headers` carries the request's own headers (the import path sends
    /// the article's referer and a browser user agent), and `allowHTTP`
    /// opens the plain-http scheme for that same path.
    static func fetchCapped(
        _ url: URL,
        maxBytes: Int = maxImageBytes,
        headers: [String: String] = [:],
        allowHTTP: Bool = false
    ) async -> Data? {
        // Diagnostics first: "web images don't render" was reported with no
        // way to tell an http-only link from a dead host from a decode
        // failure, and every one of those looks identical in the UI (a photo
        // glyph). Each rejection below says which it was — filter the log
        // for `web image` to see the reason for a given URL.
        let scheme = url.scheme?.lowercased()
        let schemeOK = scheme == "https" || (allowHTTP && scheme == "http")
        guard schemeOK else {
            Log.shared.error("Web image skipped (not https): \(url.absoluteString.prefix(120))")
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        guard let (stream, response) = try? await URLSession.shared.bytes(for: request) else {
            Log.shared.error("Web image fetch failed (transport): \(url.absoluteString.prefix(120))")
            return nil
        }
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200...299).contains(status) {
            Log.shared.error("Web image fetch returned HTTP \(status): \(url.absoluteString.prefix(120))")
            return nil
        }
        if response.expectedContentLength > 0, response.expectedContentLength > Int64(maxBytes) {
            Log.shared.error("Web image too large (\(response.expectedContentLength) bytes, cap \(maxBytes)): \(url.absoluteString.prefix(120))")
            return nil
        }
        var data = Data()
        data.reserveCapacity(1 << 20)
        do {
            for try await byte in stream {
                data.append(byte)
                if data.count > maxBytes {
                    Log.shared.error("Web image exceeded the \(maxBytes)-byte cap mid-stream: \(url.absoluteString.prefix(120))")
                    return nil
                }
            }
        } catch {
            Log.shared.error("Web image stream failed after \(data.count) bytes (\(error.localizedDescription)): \(url.absoluteString.prefix(120))")
            return nil
        }
        guard !data.isEmpty else {
            Log.shared.error("Web image returned zero bytes: \(url.absoluteString.prefix(120))")
            return nil
        }
        return data
    }

    /// Downloads and stores `urls` without decoding (the Automatic caching
    /// mode's open-a-note prefetch). Already-cached URLs are skipped.
    /// Sequential on purpose — one image in flight keeps the memory and
    /// radio footprint flat, and nothing here is on the critical path (the
    /// caller runs it detached).
    static func prefetch(_ urls: [URL]) async {
        for url in urls {
            guard loadData(for: url) == nil else { continue }
            if let data = await fetchCapped(url) {
                store(data, for: url)
            }
        }
    }

    // MARK: - Import-time image capture

    /// The bounds an imported article's images are fetched under.
    static let maxImportImages = 60
    static let maxImportImageBytes = 8 * 1024 * 1024
    /// How many image requests are in flight at once.
    static let importImageConcurrency = 6
    /// The whole capture's time budget. Past it, no NEW image is started —
    /// the note still saves with its image URLs, and the preview's own
    /// prefetch picks the stragglers up later.
    static let importImageBudget: TimeInterval = 20

    /// Downloads the images an imported body names, with the page's OWN
    /// referer and a browser user agent, and stores them in the URL-keyed
    /// disk cache.
    ///
    /// WHY this exists: the preview's prefetch fetches referer-less, and
    /// most publisher CDNs answer that with 403 — the imported article
    /// arrived full of broken-image glyphs ("no images" in the device
    /// report). Fetching them at import time, with the referer the page
    /// itself would have sent, puts the bytes in the cache: the preview
    /// renders from disk (no second request, no 403), and the images
    /// survive a reopen offline.
    ///
    /// Returns the number of images cached.
    @discardableResult
    static func cacheImages(
        in markdown: String,
        referer: URL?,
        limit: Int = maxImportImages,
        maxBytes: Int = maxImportImageBytes,
        concurrency: Int = importImageConcurrency,
        budget: TimeInterval = importImageBudget
    ) async -> Int {
        let urls = Array(remoteImageURLs(in: markdown, allowHTTP: true).prefix(limit))
        guard !urls.isEmpty else { return 0 }
        var headers: [String: String] = ["User-Agent": mobileSafariUserAgent]
        if let referer {
            headers["Referer"] = referer.absoluteString
        }
        let deadline = Date().addingTimeInterval(budget)
        var cached = 0
        var index = 0
        while index < urls.count {
            // The budget stops NEW work, not the work in flight.
            if Date() >= deadline { break }
            let chunk = Array(urls[index..<min(index + concurrency, urls.count)])
            let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
                for url in chunk {
                    group.addTask {
                        if loadData(for: url) != nil { return true }
                        guard let data = await fetchCapped(
                            url,
                            maxBytes: maxBytes,
                            headers: headers,
                            allowHTTP: true
                        ) else { return false }
                        store(data, for: url)
                        return true
                    }
                }
                var out: [Bool] = []
                for await ok in group { out.append(ok) }
                return out
            }
            cached += results.filter { $0 }.count
            index += chunk.count
        }
        if cached < urls.count {
            Log.shared.info("Web image capture: \(cached) of \(urls.count) cached (budget \(Int(budget))s)")
        } else {
            Log.shared.info("Web image capture: \(cached) images cached")
        }
        return cached
    }
}
