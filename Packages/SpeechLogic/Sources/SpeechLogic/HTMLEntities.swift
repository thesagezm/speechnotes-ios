import Foundation

/// HTML character references: the named table and two lenient decoders.
///
/// Pure Foundation on purpose — no `XMLParser` — because every reader that
/// meets HTML OUTSIDE a strict XML document uses them (MOBI's markup, the
/// markdown preview's raw-HTML walker), and because that is what lets them
/// build on Linux, where the package's logic gate runs.
enum HTMLEntities {

    /// HTML named character references beyond XML's five predefined ones.
    /// XMLParser is STRICT XML: the first `&nbsp;` in a real-world book
    /// aborts the parse, which silently TRUNCATES the chapter at that point
    /// (and the truncation used to be cached forever). The pre-parse pass
    /// below maps the common named set to Unicode so the parser never sees
    /// them; unknown names are stripped (losing a glyph beats losing the
    /// rest of the chapter).
    static let namedEntities: [String: String] = [
        "nbsp": "\u{00A0}", "iexcl": "¡", "cent": "¢", "pound": "£", "curren": "¤",
        "yen": "¥", "brvbar": "¦", "sect": "§", "uml": "¨", "copy": "©",
        "ordf": "ª", "laquo": "«", "not": "¬", "shy": "\u{00AD}", "reg": "®",
        "macr": "¯", "deg": "°", "plusmn": "±", "sup2": "²", "sup3": "³",
        "acute": "´", "micro": "µ", "para": "¶", "middot": "·", "cedil": "¸",
        "sup1": "¹", "ordm": "º", "raquo": "»", "frac14": "¼", "frac12": "½",
        "frac34": "¾", "iquest": "¿", "times": "×", "divide": "÷",
        "mdash": "—", "ndash": "–", "hellip": "…", "ldquo": "\u{201C}",
        "rdquo": "\u{201D}", "lsquo": "\u{2018}", "rsquo": "\u{2019}",
        "sbquo": "‚", "bdquo": "„", "lsaquo": "‹", "rsaquo": "›",
        "bull": "•", "dagger": "†", "Dagger": "‡", "permil": "‰",
        "prime": "′", "Prime": "″", "euro": "€", "trade": "™",
        "aacute": "á", "agrave": "à", "acirc": "â", "auml": "ä", "aring": "å",
        "aelig": "æ", "ccedil": "ç", "eacute": "é", "egrave": "è", "ecirc": "ê",
        "euml": "ë", "iacute": "í", "igrave": "ì", "icirc": "î", "ntilde": "ñ",
        "oacute": "ó", "ograve": "ò", "ocirc": "ô", "ouml": "ö", "oslash": "ø",
        "uacute": "ú", "ugrave": "ù", "ucirc": "û", "uuml": "ü", "szlig": "ß",
        "atilde": "ã", "Atilde": "Ã", "otilde": "õ", "Otilde": "Õ",
        "iuml": "ï", "Iuml": "Ï", "yuml": "ÿ", "yacute": "ý", "Yacute": "Ý",
        "eth": "ð", "ETH": "Ð", "thorn": "þ", "THORN": "Þ",
        "OElig": "Œ", "oelig": "œ", "Scaron": "Š", "scaron": "š",
        "Yuml": "Ÿ", "fnof": "ƒ", "circ": "ˆ", "tilde": "˜", "ensp": "\u{2002}",
        "emsp": "\u{2003}", "thinsp": "\u{2009}", "zwnj": "\u{200C}",
        "zwj": "\u{200D}", "lrm": "\u{200E}", "rlm": "\u{200F}",
    ]

    /// XML's five predefined entities. These are legal to the strict parser
    /// and MUST pass through this pre-pass VERBATIM — mapping `&lt;` to a
    /// literal `<` here would hand the parser broken markup (the very
    /// failure this pass exists to prevent), and stripping them (the old
    /// behavior) deleted every "&" in every book ("AT&amp;T" → "ATT").
    /// XMLParser resolves them in foundCharacters.
    private static let xmlPredefined: Set<String> = ["amp", "lt", "gt", "quot", "apos"]

    /// Rewrites `&name;` references the XML parser would reject. Numeric
    /// references (`&#8212;`, `&#x2014;`) and the five XML entities are
    /// standard XML and pass through untouched.
    static func replacingNamedEntities(_ xhtml: String) -> String {
        guard xhtml.contains("&") else { return xhtml }
        var out = ""
        out.reserveCapacity(xhtml.count)
        var i = xhtml.startIndex
        while i < xhtml.endIndex {
            let c = xhtml[i]
            if c == "&" {
                // Entity-shaped token: a letters/digits run closed by ';'
                // (cap 32 — real names are far shorter). XML-predefined →
                // verbatim; known HTML name → Unicode; UNKNOWN → strip the
                // token, because a strict parser treats ANY undefined entity
                // as fatal and one `&weirdname;` would otherwise truncate
                // the rest of the chapter.
                var j = xhtml.index(after: i)
                var name = ""
                var closed = false
                while j < xhtml.endIndex, name.count < 32 {
                    let cj = xhtml[j]
                    if cj == ";" { closed = true; break }
                    guard cj.isLetter || cj.isNumber else { break }
                    name.append(cj)
                    j = xhtml.index(after: j)
                }
                if closed {
                    if xmlPredefined.contains(name) {
                        out += "&\(name);"
                    } else {
                        out += namedEntities[name] ?? ""
                    }
                    i = xhtml.index(after: j)
                    continue
                }
            }
            out.append(c)
            i = xhtml.index(after: i)
        }
        return out
    }

    /// Lenient entity decoding for the reader paths that have NO strict XML
    /// parser after them (MOBI's HTML is one) — there `&amp;` must decode
    /// HERE, or the book reads "amp" mid-sentence. Known names and numeric
    /// references decode; an unknown `&name;` keeps its whole token verbatim
    /// (nothing downstream fatals on it, the way the EPUB path's XMLParser
    /// would).
    static func decodingEntitiesLeniently(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if c == "&" {
                var j = text.index(after: i)
                var name = ""
                var closed = false
                while j < text.endIndex, name.count < 32 {
                    let cj = text[j]
                    if cj == ";" { closed = true; break }
                    guard cj.isLetter || cj.isNumber || cj == "#" else { break }
                    name.append(cj)
                    j = text.index(after: j)
                }
                if closed, !name.isEmpty {
                    var decoded: String?
                    if name.hasPrefix("#") {
                        let digits = name.dropFirst()
                        let scalar: Unicode.Scalar?
                        if digits.first == "x" || digits.first == "X" {
                            scalar = UInt32(digits.dropFirst(), radix: 16).flatMap(Unicode.Scalar.init)
                        } else {
                            scalar = UInt32(digits).flatMap(Unicode.Scalar.init)
                        }
                        decoded = scalar.map { String(Character($0)) }
                    } else if let known = namedEntities[name] {
                        decoded = known
                    } else {
                        switch name {
                        case "amp": decoded = "&"
                        case "lt": decoded = "<"
                        case "gt": decoded = ">"
                        case "quot": decoded = "\""
                        case "apos": decoded = "'"
                        default: break
                        }
                    }
                    if let decoded {
                        out += decoded
                        i = text.index(after: j)
                        continue
                    }
                    // Unknown: the source's own stray token, verbatim.
                    out += text[i...j]
                    i = text.index(after: j)
                    continue
                }
            }
            out.append(c)
            i = text.index(after: i)
        }
        return out
    }
}
