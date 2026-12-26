import Foundation
import Markdown

/// Raw HTML inside a note, read back into reading-view blocks.
///
/// cmark hands an HTML BLOCK over as one opaque string — `<div>…</div>`,
/// `<table>…</table>`, a `<p align="center">` line and every line up to
/// the next blank one — and parses none of it. The block mapper used to
/// drop that string, which is how a pasted or imported article came back
/// from the device as "the bottom half does not render" and "some words
/// are missing": the words were in the note, cmark had just classified
/// them as raw HTML.
///
/// This walker reads the string the way a browser would, as far as a
/// reading view needs. Block tags decide the SHAPE (headings, paragraphs,
/// lists, quotes, code, tables, rules); everything else is inline content.
/// Inline content goes back through cmark AS MARKDOWN, so a `**bold**` or
/// a `$x^2$` typed inside a `<div>` is still emphasis and still maths, and
/// the entities (`&amp;`, `&#8217;`) decode — the fragment is a note first
/// and HTML second.
///
/// Tolerant by construction: a missing close tag, a stray `<`, an
/// unterminated quote. Nothing here fails — the worst case is a flatter
/// shape, never a lost word.
extension MarkdownText {

    // MARK: - Tags

    /// One parsed tag: `<img src="…" alt="…">`, `</b>`, `<br/>`.
    struct HTMLTag: Equatable {
        /// Lowercased.
        let name: String
        /// Lowercased names; values entity-decoded.
        let attributes: [String: String]
        let isClosing: Bool
        let isSelfClosing: Bool
    }

    /// Parses one tag. nil for anything that is not a tag — a comment, a
    /// doctype, a processing instruction, a bare `<`. Both readers of raw
    /// HTML come through here: the inline walk hands over cmark's
    /// `InlineHTML` nodes, the fragment walker hands over what its own
    /// tokenizer scanned.
    static func parseHTMLTag(_ raw: String) -> HTMLTag? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let (tag, end) = scanHTMLTag(Array(trimmed), from: 0), end == trimmed.count else { return nil }
        return tag
    }

    /// Scans the tag that starts at `chars[start]` (a `<`). Returns the tag
    /// and the index just past its `>`.
    private static func scanHTMLTag(_ chars: [Character], from start: Int) -> (HTMLTag, Int)? {
        var i = start + 1
        guard i < chars.count else { return nil }
        var isClosing = false
        if chars[i] == "/" {
            isClosing = true
            i += 1
        }
        guard i < chars.count, chars[i].isASCII, chars[i].isLetter else { return nil }
        var name = ""
        while i < chars.count, chars[i].isASCII,
              chars[i].isLetter || chars[i].isNumber || chars[i] == "-" || chars[i] == "_" || chars[i] == ":" || chars[i] == "." {
            name.append(chars[i])
            i += 1
        }
        var attributes: [String: String] = [:]
        while i < chars.count {
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            guard i < chars.count else { return nil }
            if chars[i] == ">" {
                return (HTMLTag(name: name.lowercased(), attributes: attributes, isClosing: isClosing, isSelfClosing: false), i + 1)
            }
            if chars[i] == "/" {
                guard i + 1 < chars.count, chars[i + 1] == ">" else { return nil }
                return (HTMLTag(name: name.lowercased(), attributes: attributes, isClosing: isClosing, isSelfClosing: true), i + 2)
            }
            var attribute = ""
            while i < chars.count, !chars[i].isWhitespace, chars[i] != "=", chars[i] != ">", chars[i] != "/" {
                attribute.append(chars[i])
                i += 1
            }
            guard !attribute.isEmpty else { return nil }
            var value = ""
            var j = i
            while j < chars.count, chars[j].isWhitespace { j += 1 }
            if j < chars.count, chars[j] == "=" {
                j += 1
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                if j < chars.count, chars[j] == "\"" || chars[j] == "'" {
                    let quote = chars[j]
                    j += 1
                    while j < chars.count, chars[j] != quote {
                        value.append(chars[j])
                        j += 1
                    }
                    // An unterminated quote is not a tag — a `<` the reader
                    // typed as a less-than sign, most likely.
                    guard j < chars.count else { return nil }
                    j += 1
                } else {
                    while j < chars.count, !chars[j].isWhitespace, chars[j] != ">" {
                        value.append(chars[j])
                        j += 1
                    }
                }
                i = j
            }
            if !isClosing {
                attributes[attribute.lowercased()] = HTMLEntities.decodingEntitiesLeniently(value)
            }
        }
        return nil
    }

    // MARK: - The fragment walker

    /// A raw HTML block as reading-view blocks (see the file comment).
    static func htmlFragmentBlocks(_ html: String) -> [MarkdownBlock] {
        var reader = HTMLFragmentReader()
        reader.read(parseHTMLTree(tokenizeHTML(html)))
        reader.closeParagraph()
        return reader.blocks
    }

    private indirect enum HTMLNode {
        case element(name: String, attributes: [String: String], children: [HTMLNode])
        case text(String)
    }

    private enum HTMLToken {
        case text(String)
        case open(HTMLTag)
        case close(HTMLTag)
    }

    /// Elements whose content is never reading content. The tokenizer drops
    /// everything up to their closing tag, markup and all — a script's
    /// source is not prose, and reading `function()` aloud is worse than
    /// silence.
    private static let rawTextElements: Set<String> = ["script", "style", "textarea", "title"]

    /// Elements that have no reading content but their own tags are
    /// balanced (the tokenizer does not look past them).
    private static let skippedElements: Set<String> = [
        "head", "iframe", "noscript", "svg", "canvas", "object", "embed",
        "video", "audio", "template", "link", "meta", "base", "input",
        "select", "option", "optgroup", "datalist", "button", "source", "track", "col",
    ]

    /// Elements that end a run of inline content.
    private static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "caption", "center", "details",
        "dialog", "dd", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer",
        "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "hr", "legend",
        "li", "main", "nav", "ol", "p", "pre", "section", "summary", "table", "tbody",
        "td", "tfoot", "th", "thead", "tr", "ul",
    ]

    private static func tokenizeHTML(_ html: String) -> [HTMLToken] {
        let chars = Array(html)
        var tokens: [HTMLToken] = []
        var text = ""
        func flushText() {
            if !text.isEmpty {
                tokens.append(.text(text))
                text = ""
            }
        }
        var i = 0
        while i < chars.count {
            guard chars[i] == "<" else {
                text.append(chars[i])
                i += 1
                continue
            }
            // A comment or a doctype is not content. An unterminated one
            // runs to the end of the fragment, exactly as it would swallow
            // the rest of the page.
            if i + 1 < chars.count, chars[i + 1] == "!" || chars[i + 1] == "?" {
                flushText()
                var j = i + 2
                while j < chars.count, chars[j] != ">" { j += 1 }
                i = min(j + 1, chars.count)
                continue
            }
            guard let (tag, end) = scanHTMLTag(chars, from: i) else {
                // Not a tag at all: the `<` is a less-than sign the reader
                // typed, and it stays in the text.
                text.append("<")
                i += 1
                continue
            }
            flushText()
            tokens.append(tag.isClosing ? .close(tag) : .open(tag))
            i = end
            if !tag.isClosing, !tag.isSelfClosing, rawTextElements.contains(tag.name) {
                i = closingTagIndex(in: chars, name: tag.name, from: i)
            }
        }
        flushText()
        return tokens
    }

    /// Where `</name` next starts at or after `from`, or the end of the
    /// fragment. The name must end the tag: `</title>` closes a title,
    /// `</titlex>` does not.
    private static func closingTagIndex(in chars: [Character], name: String, from start: Int) -> Int {
        guard start < chars.count else { return chars.count }
        let lowered = String(chars[start...]).lowercased()
        let target = "</" + name
        var searchFrom = lowered.startIndex
        while let range = lowered.range(of: target, range: searchFrom..<lowered.endIndex) {
            if range.upperBound == lowered.endIndex {
                return start + lowered.distance(from: lowered.startIndex, to: range.lowerBound)
            }
            let next = lowered[range.upperBound]
            if next == ">" || next == "/" || next.isWhitespace {
                return start + lowered.distance(from: lowered.startIndex, to: range.lowerBound)
            }
            searchFrom = range.upperBound
        }
        return chars.count
    }

    /// Tokens → a tree. HTML's implied closes are honoured where notes
    /// actually meet them (`<li>` after `<li>`, table cells and rows), and
    /// anything left open at the end is closed there — a fragment that was
    /// cut in two by a blank line still reads.
    private static func parseHTMLTree(_ tokens: [HTMLToken]) -> [HTMLNode] {
        var root: [HTMLNode] = []
        var stack: [(name: String, attributes: [String: String], children: [HTMLNode])] = []

        func closeTop() {
            guard let top = stack.popLast() else { return }
            let node = HTMLNode.element(name: top.name, attributes: top.attributes, children: top.children)
            if stack.isEmpty {
                root.append(node)
            } else {
                stack[stack.count - 1].children.append(node)
            }
        }

        for token in tokens {
            switch token {
            case .text(let text):
                let node = HTMLNode.text(text)
                if stack.isEmpty { root.append(node) } else { stack[stack.count - 1].children.append(node) }

            case .close(let tag):
                guard let index = stack.lastIndex(where: { $0.name == tag.name }) else { continue }
                while stack.count > index { closeTop() }

            case .open(let tag):
                // What this opening tag closes first.
                switch tag.name {
                case "li":
                    // An `<li>` closes the previous item — unless a nested
                    // list is open in between, which belongs to that item.
                    if let item = stack.lastIndex(where: { $0.name == "li" }),
                       !stack[item...].contains(where: { $0.name == "ul" || $0.name == "ol" }) {
                        while stack.count > item { closeTop() }
                    }
                case "dd", "dt":
                    if let term = stack.lastIndex(where: { $0.name == "dd" || $0.name == "dt" }) {
                        while stack.count > term { closeTop() }
                    }
                case "tr", "thead", "tbody", "tfoot":
                    while let top = stack.last, ["td", "th", "tr", "thead", "tbody", "tfoot"].contains(top.name) {
                        closeTop()
                    }
                case "td", "th":
                    while let top = stack.last, top.name == "td" || top.name == "th" { closeTop() }
                default:
                    // A block-level tag closes an open paragraph — HTML's
                    // own rule, and what makes `<p>one<p>two` two paragraphs.
                    if blockElements.contains(tag.name),
                       let paragraph = stack.lastIndex(where: { $0.name == "p" }) {
                        while stack.count > paragraph { closeTop() }
                    }
                }
                let node = HTMLNode.element(name: tag.name, attributes: tag.attributes, children: [])
                if tag.isSelfClosing || isVoidElement(tag.name) {
                    if stack.isEmpty { root.append(node) } else { stack[stack.count - 1].children.append(node) }
                } else {
                    stack.append((tag.name, tag.attributes, []))
                }
            }
        }
        while !stack.isEmpty { closeTop() }
        return root
    }

    /// Elements that never have a closing tag.
    private static func isVoidElement(_ name: String) -> Bool {
        ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"].contains(name)
    }

    // MARK: - The reader

    /// Walks the tree and fills `blocks`. A struct on purpose: a nested
    /// block context (a `<div>`, a table cell) is a COPY with its own
    /// paragraph and style state, so a style tag left open inside it stays
    /// inside it.
    private struct HTMLFragmentReader {
        var blocks: [MarkdownBlock] = []
        /// Inline content collected for the paragraph being read.
        private var pending: [StyledSpan] = []
        /// The style tags left open at this level — `<b>` without its
        /// closing tag keeps the rest of the block bold, as in a browser.
        private var style = InlineStyle()

        /// Block context: consecutive inline nodes are one paragraph, and
        /// every block element ends the paragraph before it.
        mutating func read(_ nodes: [HTMLNode]) {
            var run: [HTMLNode] = []
            for node in nodes {
                if case .element(let name, _, _) = node, blockElements.contains(name) {
                    readInline(run)
                    run = []
                    readBlock(node)
                } else {
                    run.append(node)
                }
            }
            readInline(run)
        }

        private mutating func readInline(_ nodes: [HTMLNode]) {
            guard !nodes.isEmpty else { return }
            let (spans, endStyle) = flattenInline(nodes, style: style)
            style = endStyle
            pending.append(contentsOf: spans)
            closeParagraph()
        }

        /// The paragraph being collected, as a block — if it holds
        /// anything but the markup's own whitespace.
        mutating func closeParagraph() {
            let spans = edgeTrimmed(pending)
            pending = []
            guard !spans.isEmpty else { return }
            appendParagraph(spans, to: &blocks)
        }

        private mutating func readBlock(_ node: HTMLNode) {
            guard case .element(let name, let attributes, let children) = node else { return }
            closeParagraph()
            switch name {
            case "hr":
                blocks.append(.divider)

            case "h1", "h2", "h3", "h4", "h5", "h6":
                let spans = edgeTrimmed(flattenInline(children, style: style).spans)
                if !spans.isEmpty {
                    let level = name.dropFirst().first?.wholeNumberValue ?? 6
                    blocks.append(.heading(level: level, text: spans.map(\.text).joined(), spans: spans))
                }

            case "p", "dd", "figcaption", "caption", "address", "legend":
                pending.append(contentsOf: flattenInline(children, style: style).spans)
                closeParagraph()

            case "dt", "summary":
                // A term or a disclosure summary leads its own text.
                var lead = style
                lead.bold = true
                pending.append(contentsOf: flattenInline(children, style: lead).spans)
                closeParagraph()

            case "pre":
                let (language, code) = preformatted(children, attributes: attributes)
                if !code.isEmpty { blocks.append(.code(language: language, text: code)) }

            case "blockquote":
                let lines = quoteLines(children)
                if !lines.isEmpty {
                    let spans = MarkdownText.joinedLines(lines)
                    blocks.append(.quote(spans.map(\.text).joined(), spans: spans))
                }

            case "ul", "ol", "li":
                let items = listItems(in: node, level: 0)
                if !items.isEmpty {
                    // A stray `<li>` (no list around it) is a one-item
                    // bullet list — the reader still sees a bullet.
                    blocks.append(name == "ol"
                        ? .orderedList(items: items, start: Self.startNumber(attributes))
                        : .bulletList(items: items))
                }

            case "tr":
                // A row without its table — a fragment cut mid-table.
                let cells = rowCells(node)
                if !cells.isEmpty { blocks.append(.table(headers: cells, rows: [])) }

            case "table":
                if let table = tableBlock(children) { blocks.append(table) }

            default:
                guard !skippedElements.contains(name) else { return }
                // A container (div, section, figure, details…): its
                // children are a block context of their own.
                var inner = self
                inner.blocks = []
                inner.pending = []
                inner.read(children)
                inner.closeParagraph()
                blocks.append(contentsOf: inner.blocks)
            }
        }

        // Lists

        /// The items of a `<ul>`/`<ol>` (or a stray `<li>`), a nested list
        /// one level deeper — the same flattening the markdown path uses.
        private func listItems(in node: HTMLNode, level: Int) -> [ListItem] {
            guard case .element(_, _, let children) = node else { return [] }
            var items: [ListItem] = []
            for child in children {
                guard case .element("li", _, let itemChildren) = child else { continue }
                // A leading checkbox is a task (GFM's own HTML shape).
                var isTask = false
                var isDone = false
                var inlineRun: [HTMLNode] = []
                var nestedLists: [HTMLNode] = []
                var metContent = false
                for itemChild in itemChildren {
                    if case .element(let childName, _, _) = itemChild, childName == "ul" || childName == "ol" {
                        nestedLists.append(itemChild)
                        metContent = true
                        continue
                    }
                    if !metContent, case .element("input", let inputAttributes, _) = itemChild,
                       inputAttributes["type"]?.lowercased() == "checkbox" {
                        isTask = true
                        isDone = inputAttributes["checked"] != nil
                        metContent = true
                        continue
                    }
                    if case .text(let text) = itemChild, text.allSatisfy(\.isWhitespace), !metContent {
                        continue
                    }
                    metContent = true
                    inlineRun.append(itemChild)
                }
                let (spans, _) = flattenInline(inlineRun, style: style)
                let own = edgeTrimmed(spans)
                let text = own.map(\.text).joined()
                if !text.isEmpty || isTask {
                    items.append(ListItem(level: level, text: text, isTask: isTask, isDone: isDone, spans: own))
                }
                for list in nestedLists {
                    items.append(contentsOf: listItems(in: list, level: level + 1))
                }
            }
            return items
        }

        /// `<ol start="3">` — the number the first item wears.
        private static func startNumber(_ attributes: [String: String]) -> Int {
            max(1, Int(attributes["start"] ?? "") ?? 1)
        }

        // Quotes

        /// A blockquote's content, one line per block — the same shape the
        /// markdown path gives a `>` block.
        private func quoteLines(_ children: [HTMLNode]) -> [[StyledSpan]] {
            var inner = self
            inner.blocks = []
            inner.pending = []
            inner.read(children)
            inner.closeParagraph()
            return inner.blocks.compactMap(Self.line)
        }

        private static func line(of block: MarkdownBlock) -> [StyledSpan]? {
            let lines = MarkdownText.displayLines(of: block)
            return lines.isEmpty ? nil : MarkdownText.joinedLines(lines.map(\.spans))
        }

        // Code

        /// A `<pre>`: verbatim text, entities decoded, tags transparent;
        /// the language off `class="language-…"` on the `<pre>` or its
        /// `<code>`.
        private func preformatted(_ children: [HTMLNode], attributes: [String: String]) -> (String?, String) {
            var text = rawPreformatted(children)
            // The newline right after `<pre>` and the one before `</pre>`
            // are the markup's line breaks, not blank lines in the code.
            if text.hasPrefix("\n") { text.removeFirst() }
            if text.hasSuffix("\n") { text.removeLast() }
            var language: String?
            var classLists = [attributes["class"]]
            for child in children {
                if case .element("code", let codeAttributes, _) = child { classLists.append(codeAttributes["class"]) }
            }
            for list in classLists {
                guard let list, let range = list.range(of: "language-") else { continue }
                language = String(list[range.upperBound...].prefix { !$0.isWhitespace })
                break
            }
            return (language, text)
        }

        // Tables

        private func tableBlock(_ children: [HTMLNode]) -> MarkdownBlock? {
            let rows = Self.rows(in: children).map { rowCells($0) }.filter { !$0.isEmpty }
            guard let headers = rows.first else { return nil }
            return .table(headers: headers, rows: Array(rows.dropFirst()))
        }

        /// Every `<tr>` under a table's sections, in document order.
        private static func rows(in nodes: [HTMLNode]) -> [HTMLNode] {
            var out: [HTMLNode] = []
            for node in nodes {
                guard case .element(let name, _, let children) = node else { continue }
                if name == "tr" {
                    out.append(node)
                } else if ["thead", "tbody", "tfoot"].contains(name) {
                    out.append(contentsOf: rows(in: children))
                }
            }
            return out
        }

        /// The cells of one row, one span list per cell.
        private func rowCells(_ row: HTMLNode) -> [[StyledSpan]] {
            guard case .element(_, _, let children) = row else { return [] }
            return children.compactMap { cell in
                guard case .element(let name, _, let cellChildren) = cell, name == "td" || name == "th" else { return nil }
                var cellStyle = style
                cellStyle.bold = name == "th"
                let spans = edgeTrimmed(flattenInline(cellChildren, style: cellStyle).spans)
                return spans.isEmpty ? nil : spans
            }
        }
    }

    // MARK: - Inline content

    /// Inline nodes as spans, and the style their tags leave open at the
    /// end. A block element met here (a `<p>` inside a list item, a table
    /// inside a heading) is a line break and its content — never a loss.
    private static func flattenInline(
        _ nodes: [HTMLNode],
        style base: InlineStyle
    ) -> (spans: [StyledSpan], endStyle: InlineStyle) {
        var style = base
        var out: [StyledSpan] = []

        func append(_ nodes: [HTMLNode]) {
            let (inner, endStyle) = flattenInline(nodes, style: style)
            out.append(contentsOf: inner)
            style = endStyle
        }

        func lineBreak() {
            if out.last?.text.hasSuffix("\n") != true { out.append(StyledSpan(text: "\n")) }
        }

        for node in nodes {
            switch node {
            case .text(let text):
                // cmark trims the ends of what it parses, so the edge
                // spaces are noted here and put back: "Hello <b>world</b>"
                // must not come out "Helloworld".
                let collapsed = collapseWhitespace(text)
                var spans = inlineSpans(trimmedEdges(collapsed), style: style)
                if collapsed.hasPrefix(" ") { spans.insert(StyledSpan(text: " "), at: 0) }
                if collapsed.count > 1, collapsed.hasSuffix(" ") { spans.append(StyledSpan(text: " ")) }
                out.append(contentsOf: spans)

            case .element(let name, let attributes, let children):
                // The flag a style tag sets is put back when the tag
                // closes, so `<b><i>x</i>y</b>z` is bold-italic, bold, plain.
                switch name {
                case "br":
                    lineBreak()
                case "img":
                    if let source = attributes["src"], !source.isEmpty {
                        let alt = attributes["alt"] ?? ""
                        out.append(StyledSpan(
                            text: alt,
                            bold: style.bold, italic: style.italic, code: false, strike: style.strike,
                            linkURL: style.link, imageAlt: alt, imageURL: source
                        ))
                    }
                case "b", "strong":
                    let was = style.bold
                    style.bold = true
                    append(children)
                    style.bold = was
                case "i", "em":
                    let was = style.italic
                    style.italic = true
                    append(children)
                    style.italic = was
                case "s", "strike", "del":
                    let was = style.strike
                    style.strike = true
                    append(children)
                    style.strike = was
                case "code", "tt", "kbd", "samp":
                    let was = style.code
                    style.code = true
                    append(children)
                    style.code = was
                case "a":
                    let was = style.link
                    style.link = attributes["href"].flatMap { $0.isEmpty ? nil : $0 }
                    append(children)
                    style.link = was
                case "q":
                    out.append(style.span("\""))
                    append(children)
                    out.append(style.span("\""))
                case "input":
                    if attributes["type"]?.lowercased() == "checkbox" {
                        out.append(style.span(attributes["checked"] == nil ? "☐ " : "☑ "))
                    }
                case "hr":
                    lineBreak()
                    out.append(StyledSpan(text: "—"))
                    lineBreak()
                case "pre":
                    lineBreak()
                    out.append(contentsOf: codeSpans(rawPreformatted(children)))
                    lineBreak()
                default:
                    if skippedElements.contains(name) {
                        break
                    }
                    if blockElements.contains(name) {
                        lineBreak()
                        append(children)
                        lineBreak()
                    } else {
                        // A transparent inline element: span, sup, sub, u,
                        // mark, picture, label…
                        append(children)
                    }
                }
            }
        }
        return (out, style)
    }

    /// What a `<pre>` holds, as the reader typed it: text verbatim,
    /// entities decoded, every other tag transparent (a `<br>` is a line
    /// break, a `<span>` is nothing).
    private static func rawPreformatted(_ children: [HTMLNode]) -> String {
        var out = ""
        for node in children {
            switch node {
            case .text(let text):
                out += HTMLEntities.decodingEntitiesLeniently(text)
            case .element(let name, _, let inner):
                if name == "br" { out += "\n" } else if !skippedElements.contains(name) { out += rawPreformatted(inner) }
            }
        }
        return out
    }

    /// Code text as code spans, one per line, the breaks kept.
    private static func codeSpans(_ code: String) -> [StyledSpan] {
        var out: [StyledSpan] = []
        for line in code.split(separator: "\n", omittingEmptySubsequences: false) {
            if !out.isEmpty { out.append(StyledSpan(text: "\n", code: true)) }
            out.append(StyledSpan(text: String(line), code: true))
        }
        return out
    }

    /// A text node with its edge spaces off.
    private static func trimmedEdges(_ text: String) -> String {
        var text = text
        if text.hasPrefix(" ") { text.removeFirst() }
        if text.hasSuffix(" ") { text.removeLast() }
        return text
    }

    /// A run of text from raw HTML, as inline spans.
    ///
    /// The text goes back to cmark AS MARKDOWN (see the file comment). Only
    /// the INLINE result is taken: whatever block shape cmark guesses for a
    /// loose fragment — a heading mark, a list number — must not cost a
    /// word, so every block contributes its inline content, with a break
    /// between blocks.
    static func inlineSpans(_ text: String, style: InlineStyle) -> [StyledSpan] {
        guard !text.isEmpty else { return [] }
        let document = Document(parsing: protectMath(normalize(text)))
        var out: [StyledSpan] = []
        for block in document.children {
            appendInlineContent(of: block, style: style, into: &out)
        }
        return cleaned(out)
    }

    private static func appendInlineContent(
        of node: any Markup,
        style: InlineStyle,
        into out: inout [StyledSpan]
    ) {
        if isBlockNode(node) {
            for child in node.children {
                if !out.isEmpty, out.last?.text.hasSuffix("\n") != true {
                    out.append(StyledSpan(text: "\n"))
                }
                appendInlineContent(of: child, style: style, into: &out)
            }
        } else {
            collectSpans(CollectionOfOne(node), style: style, into: &out)
        }
    }

    /// A block-level AST node: its children are blocks or inlines, and only
    /// the inlines carry text. Everything else is an inline node or
    /// container, which the inline walk knows how to read.
    private static func isBlockNode(_ node: any Markup) -> Bool {
        node is Paragraph || node is Heading || node is Markdown.ListItem
            || node is BlockQuote || node is UnorderedList || node is OrderedList
            || node is Table || node is Table.Head || node is Table.Body
            || node is Table.Row || node is Table.Cell
    }

    /// HTML whitespace: any run of spaces, tabs and newlines is one space.
    private static func collapseWhitespace(_ text: String) -> String {
        guard text.contains(where: \.isWhitespace) else { return text }
        var out = ""
        var pendingSpace = false
        for character in text {
            if character.isWhitespace {
                pendingSpace = true
            } else {
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.append(character)
            }
        }
        if pendingSpace { out.append(" ") }
        return out
    }

    /// A paragraph's leading and trailing whitespace removed — the tag's
    /// own indentation and line breaks, which are not content. A picture or
    /// a formula is never trimmed away.
    private static func edgeTrimmed(_ spans: [StyledSpan]) -> [StyledSpan] {
        var out = spans
        func isBlank(_ span: StyledSpan) -> Bool {
            !span.isImage && !span.isMath && span.text.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }
        }
        while let first = out.first, isBlank(first) { out.removeFirst() }
        while let last = out.last, isBlank(last) { out.removeLast() }
        if !out.isEmpty, !out[0].isImage, !out[0].isMath {
            out[0].text = String(out[0].text.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }))
        }
        let lastIndex = out.count - 1
        if lastIndex >= 0, !out[lastIndex].isImage, !out[lastIndex].isMath {
            out[lastIndex].text = String(out[lastIndex].text.reversed().drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).reversed())
        }
        return cleaned(out)
    }
}
