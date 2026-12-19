import Foundation

/// EPUB → MOBI (Mobipocket 6) converter. Produces files every Kindle can open when side-loaded over USB.
public enum MOBIWriter {
    static let recordSize = 4096

    public static func convert(epub url: URL, meta: BookMetadata, cover: Data?, asin: String, to dest: URL) throws {
        let epub = try EPUB(url: url)
        let flat = Flattener(epub: epub, hasCover: cover != nil)
        flat.run()
        var text = flat.out
        flat.patch(&text)

        // Text records, each followed by the multibyte-overlap trailing entry.
        var records: [Data] = []
        var pos = 0
        while pos < text.count {
            let end = min(pos + recordSize, text.count)
            var rec = PalmDoc.compress(text.sub(pos, end - pos))
            let overlap = overlapBytes(text, end: end)
            rec.append(overlap)
            rec.append(UInt8(overlap.count))
            records.append(rec)
            pos = end
        }
        if records.isEmpty { records.append(Data([0])) }
        let textRecordCount = records.count

        var imageRecords: [Data] = []
        if let cover, let jpg = ImageUtil.kindleJPEG(cover, maxPixel: 1600, maxBytes: 250_000) { imageRecords.append(jpg) }
        let coverIncluded = !imageRecords.isEmpty
        if cover != nil && !coverIncluded { imageRecords.append(Data()) } // keep recindex numbering stable
        imageRecords.append(contentsOf: flat.imageData)
        imageRecords = imageRecords.map { $0.isEmpty ? (ImageUtil.kindleJPEG(blankPixel) ?? Data()) : $0 }

        let firstImage = imageRecords.isEmpty ? nil : textRecordCount + 1
        let lastContent = textRecordCount + imageRecords.count
        let header = record0(meta: meta, asin: asin, textLength: text.count, textRecords: textRecordCount,
                             firstImage: firstImage, lastContent: lastContent, hasCover: coverIncluded)
        let all = [header] + records + imageRecords + [Data([0xE9, 0x8E, 0x0D, 0x0A])]
        try pdb(name: meta.title, records: all).write(to: dest, options: .atomic)
    }

    static let blankPixel: Data = {
        // 1×1 white PNG
        Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==")!
    }()

    /// Bytes past `end` that complete a UTF-8 character split by the record boundary.
    static func overlapBytes(_ text: Data, end: Int) -> Data {
        guard end < text.count else { return Data() }
        var p = end - 1
        while p > end - 4, p > 0, text.u8(p) & 0xC0 == 0x80 { p -= 1 }
        let lead = text.u8(p)
        let len = lead < 0x80 ? 1 : lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
        let charEnd = min(p + len, text.count)
        return charEnd > end ? text.sub(end, charEnd - end) : Data()
    }

    static func record0(meta: BookMetadata, asin: String, textLength: Int, textRecords: Int, firstImage: Int?,
                        lastContent: Int, hasCover: Bool) -> Data {
        var exth: [(UInt32, Data)] = []
        func s(_ t: UInt32, _ v: String?) { if let v, !v.isEmpty { exth.append((t, Data(v.utf8))) } }
        func n(_ t: UInt32, _ v: UInt32) { var d = Data(); d.appendBE32(v); exth.append((t, d)) }
        for a in meta.authors { s(100, a) }
        s(101, meta.publisher); s(103, meta.summary); s(104, meta.isbn)
        for t in meta.tags { s(105, t) }
        s(106, meta.published); s(113, asin); s(501, "EBOK"); s(503, meta.title); s(504, asin)
        s(524, meta.language ?? "en")
        if hasCover { n(201, 0); n(202, 0); n(203, 0) }
        let exthData = MOBIHeader.exthBlock(exth)

        var r = Data()
        // PalmDOC header
        r.appendBE16(2); r.appendBE16(0); r.appendBE32(UInt32(textLength)); r.appendBE16(UInt16(textRecords))
        r.appendBE16(UInt16(recordSize)); r.appendBE16(0); r.appendBE16(0)
        // MOBI header (0xE8 bytes, starting at 0x10)
        r.append(Data("MOBI".utf8)); r.appendBE32(0xE8); r.appendBE32(2); r.appendBE32(65001)
        r.appendBE32(UInt32.random(in: 1...UInt32.max)); r.appendBE32(6)
        for _ in 0..<10 { r.appendBE32(0xFFFF_FFFF) }           // 0x28–0x4C index slots
        r.appendBE32(UInt32(textRecords + 1))                   // 0x50 first non-book record
        r.appendBE32(0); r.appendBE32(0)                        // 0x54/0x58 full name offset/len (patched)
        r.appendBE32(locale(meta.language)); r.appendBE32(0); r.appendBE32(0) // 0x5C locale, in/out lang
        r.appendBE32(6)                                         // 0x68 min version
        r.appendBE32(firstImage.map { UInt32($0) } ?? 0xFFFF_FFFF) // 0x6C first image
        for _ in 0..<4 { r.appendBE32(0) }                      // 0x70–0x7C huffman
        r.appendBE32(0x50)                                      // 0x80 EXTH flags
        r.append(Data(count: 32))                               // 0x84–0xA3
        r.appendBE32(0xFFFF_FFFF)                               // 0xA4
        r.appendBE32(0xFFFF_FFFF); r.appendBE32(0); r.appendBE32(0); r.appendBE32(0) // 0xA8 DRM
        r.append(Data(count: 8))                                // 0xB8
        r.appendBE16(1); r.appendBE16(UInt16(lastContent))      // 0xC0 first/last content
        r.appendBE32(1)                                         // 0xC4
        r.appendBE32(0xFFFF_FFFF); r.appendBE32(1)              // 0xC8 FCIS
        r.appendBE32(0xFFFF_FFFF); r.appendBE32(1)              // 0xD0 FLIS
        r.append(Data(count: 8))                                // 0xD8
        r.appendBE32(0xFFFF_FFFF); r.appendBE32(0); r.appendBE32(0xFFFF_FFFF); r.appendBE32(0xFFFF_FFFF) // 0xE0–0xEC
        r.appendBE32(1)                                         // 0xF0 extra data flags: multibyte
        r.appendBE32(0xFFFF_FFFF)                               // 0xF4 INDX
        assert(r.count == 0xF8)
        r.append(exthData)
        let title = Data(meta.title.utf8)
        r.setBE32(0x54, UInt32(r.count)); r.setBE32(0x58, UInt32(title.count))
        r.append(title)
        r.append(contentsOf: [0, 0])
        while r.count % 4 != 0 { r.append(0) }
        return r
    }

    static func locale(_ lang: String?) -> UInt32 {
        let table: [String: UInt32] = ["en": 9, "fr": 12, "de": 7, "es": 10, "it": 16, "nl": 19, "pt": 22, "ru": 25,
                                       "ja": 17, "zh": 4, "sv": 29, "da": 6, "fi": 11, "nb": 20, "no": 20, "pl": 21, "he": 13]
        return table[String((lang ?? "en").lowercased().prefix(2))] ?? 9
    }

    static func pdb(name: String, records: [Data]) -> Data {
        var d = Data()
        let ascii = name.folding(options: .diacriticInsensitive, locale: nil)
            .replacingOccurrences(of: "[^A-Za-z0-9-]+", with: "_", options: .regularExpression)
        var nameBytes = Data(ascii.utf8.prefix(31)); nameBytes.append(Data(count: 32 - nameBytes.count))
        d.append(nameBytes)
        let now = UInt32(Date().timeIntervalSince1970)
        d.appendBE16(0); d.appendBE16(0); d.appendBE32(now); d.appendBE32(now); d.appendBE32(0); d.appendBE32(0)
        d.appendBE32(0); d.appendBE32(0)
        d.append(Data("BOOKMOBI".utf8))
        d.appendBE32(UInt32(2 * records.count - 1)); d.appendBE32(0); d.appendBE16(UInt16(records.count))
        var offset = 78 + 8 * records.count + 2
        for (i, r) in records.enumerated() {
            d.appendBE32(UInt32(offset)); d.append(0)
            d.append(UInt8(((2 * i) >> 16) & 0xFF)); d.appendBE16(UInt16((2 * i) & 0xFFFF))
            offset += r.count
        }
        d.append(contentsOf: [0, 0])
        for r in records { d.append(r) }
        return d
    }
}

// MARK: - XHTML flattening

private struct Style {
    var italic: Bool?, bold: Bool?, underline: Bool?, hidden: Bool?, pageBreak: Bool?, align: String??

    mutating func merge(_ o: Style) {
        if let v = o.italic { italic = v }; if let v = o.bold { bold = v }; if let v = o.underline { underline = v }
        if let v = o.hidden { hidden = v }; if let v = o.pageBreak { pageBreak = v }; if let v = o.align { align = v }
    }

    static func parse(_ decls: String) -> Style {
        var s = Style()
        for decl in decls.split(separator: ";") {
            let kv = decl.split(separator: ":", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let k = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            let v = kv[1].replacingOccurrences(of: "!important", with: "").trimmingCharacters(in: .whitespaces).lowercased()
            switch k {
            case "font-style": s.italic = v == "italic" || v == "oblique"
            case "font-weight": s.bold = v == "bold" || v == "bolder" || (Int(v) ?? 400) >= 600
            case "text-decoration", "text-decoration-line": s.underline = v.contains("underline")
            case "display": if v == "none" { s.hidden = true }
            case "page-break-before", "break-before": s.pageBreak = ["always", "page", "left", "right"].contains(v)
            case "text-align": s.align = (v == "center" || v == "right") ? .some(v) : .some(nil)
            default: break
            }
        }
        return s
    }
}

private final class CSSRules {
    var byTag: [String: Style] = [:], byClass: [String: Style] = [:], byTagClass: [String: Style] = [:]

    func add(_ css: String) {
        var s = css.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)[...]
        while let brace = s.firstIndex(of: "{") {
            let prelude = s[..<brace].trimmingCharacters(in: .whitespacesAndNewlines)
            // find the matching close brace
            var depth = 0, i = brace
            while i < s.endIndex {
                if s[i] == "{" { depth += 1 } else if s[i] == "}" { depth -= 1; if depth == 0 { break } }
                i = s.index(after: i)
            }
            let body = s[s.index(after: brace)..<min(i, s.endIndex)]
            s = i < s.endIndex ? s[s.index(after: i)...] : ""
            if prelude.hasPrefix("@") {
                if prelude.hasPrefix("@media") { add(String(body)) } // flatten media queries
                continue
            }
            let style = Style.parse(String(body))
            for sel in prelude.split(separator: ",") {
                let last = sel.split(whereSeparator: { " >+~".contains($0) }).last.map(String.init) ?? ""
                if last.isEmpty || last.contains(":") || last.contains("[") || last.contains("#") { continue }
                let parts = last.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
                let tag = parts[0].lowercased(), classes = parts.dropFirst().filter { !$0.isEmpty }
                if let cls = classes.last {
                    if tag.isEmpty || tag == "*" { byClass[cls, default: Style()].merge(style) }
                    else { byTagClass[tag + "." + cls, default: Style()].merge(style) }
                } else if !tag.isEmpty {
                    byTag[tag, default: Style()].merge(style)
                }
            }
        }
    }

    func style(for el: XMLElement, tag: String) -> Style {
        var s = byTag[tag] ?? Style()
        for cls in (el.attr("class") ?? "").split(separator: " ").map(String.init) {
            if let c = byClass[cls] { s.merge(c) }
            if let c = byTagClass[tag + "." + cls] { s.merge(c) }
        }
        if let inline = el.attr("style") { s.merge(Style.parse(inline)) }
        return s
    }
}

private final class Flattener {
    let epub: EPUB
    let css = CSSRules()
    var out = Data()
    var anchors: [String: Int] = [:]
    var patches: [(at: Int, target: String)] = []
    var imageData: [Data] = []
    var imageIndex: [String: Int] = [:]
    let imageBase: Int

    static let skip: Set<String> = ["head", "script", "style", "title", "meta", "link", "noscript", "iframe", "object", "video", "audio", "math"]
    static let blocks: [String: String] = [
        "p": "p", "div": "div", "h1": "h1", "h2": "h2", "h3": "h3", "h4": "h4", "h5": "h5", "h6": "h6",
        "blockquote": "blockquote", "ul": "ul", "ol": "ol", "li": "li", "dl": "dl", "dt": "dt", "dd": "dd",
        "table": "table", "tr": "tr", "td": "td", "th": "th", "pre": "pre", "center": "div",
        "section": "div", "article": "div", "header": "div", "footer": "div", "aside": "div", "main": "div",
        "nav": "div", "figure": "div", "figcaption": "div", "address": "div", "caption": "div",
    ]
    static let inlines: [String: String] = [
        "b": "b", "strong": "b", "i": "i", "em": "i", "cite": "i", "var": "i", "dfn": "i", "u": "u", "ins": "u",
        "s": "s", "strike": "s", "del": "s", "sup": "sup", "sub": "sub", "small": "small", "big": "big",
        "code": "code", "tt": "tt", "kbd": "code", "samp": "code",
    ]
    static let italicTags: Set<String> = ["i", "em", "cite", "var", "dfn"]
    static let boldTags: Set<String> = ["b", "strong", "h1", "h2", "h3", "h4", "h5", "h6", "th"]

    init(epub: EPUB, hasCover: Bool) {
        self.epub = epub
        imageBase = hasCover ? 2 : 1
    }

    func emit(_ s: String) { out.append(contentsOf: s.utf8) }

    func emitText(_ s: String) {
        guard !s.isEmpty else { return }
        emit(s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;"))
    }

    func filepos(_ target: String) {
        emit("filepos=")
        patches.append((out.count, target))
        emit("0000000000")
    }

    func run() {
        for item in epub.manifest.values where item.mediaType == "text/css" {
            if let d = epub.zip.read(item.path), let s = String(data: d, encoding: .utf8) { css.add(s) }
        }
        let toc = epub.tableOfContents()
        emit("<html><head><guide>")
        if !toc.isEmpty { emit("<reference type=\"toc\" title=\"Table of Contents\" "); filepos("__toc__"); emit(" />") }
        emit("</guide></head><body>")
        for (i, item) in epub.spine.enumerated() where item.mediaType.contains("html") || item.mediaType.contains("xml") {
            if i > 0 { emit("<mbp:pagebreak />") }
            anchors[item.path] = out.count
            addDocument(item)
        }
        if !toc.isEmpty {
            emit("<mbp:pagebreak />")
            anchors["__toc__"] = out.count
            emit("<h2>Contents</h2>")
            for e in toc where e.level < 3 {
                emit("<div>" + String(repeating: "&#160;", count: e.level * 4) + "<a ")
                filepos(e.path)
                emit(">"); emitText(e.title); emit("</a></div>")
            }
        }
        emit("</body></html>")
    }

    func addDocument(_ item: EPUB.Item) {
        guard let raw = epub.zip.read(item.path) else { return }
        let doc = (try? XMLDocument(data: HTMLText.fixEntities(raw), options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace]))
            ?? (try? XMLDocument(data: raw, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever, .nodePreserveWhitespace]))
        guard let root = doc?.rootElement() else { return }
        for style in root.descendants("style") { css.add(style.stringValue ?? "") }
        let body = root.descendants("body").first ?? root
        if let id = body.attr("id") { anchors[item.path + "#" + id] = out.count }
        for c in body.children ?? [] { walk(c, item.path) }
    }

    func walk(_ node: XMLNode, _ doc: String) {
        switch node.kind {
        case .text: emitText(node.stringValue ?? "")
        case .element: element(node as! XMLElement, doc)
        default: break
        }
    }

    func element(_ el: XMLElement, _ doc: String) {
        let tag = (el.localName ?? "").lowercased()
        if Self.skip.contains(tag) { return }
        let style = css.style(for: el, tag: tag)
        if style.hidden == true { return }
        if let id = el.attr("id") { anchors[doc + "#" + id] = out.count }
        if tag == "a", let name = el.attr("name") { anchors[doc + "#" + name] = out.count }
        if style.pageBreak == true, out.count > 0 { emit("<mbp:pagebreak />") }

        switch tag {
        case "img": image(el.attr("src"), doc); return
        case "image": image(el.attr("href"), doc); return
        case "svg": for i in el.descendants("image") { image(i.attr("href"), doc) }; return
        case "br": emit("<br />"); return
        case "hr": emit("<hr />"); return
        default: break
        }

        var open = "", close = ""
        if let b = Self.blocks[tag] {
            let align = (style.align ?? nil).map { " align=\"\($0)\"" } ?? ""
            open = "<\(b)\(align)>"; close = "</\(b)>"
        } else if let i = Self.inlines[tag] {
            open = "<\(i)>"; close = "</\(i)>"
        } else if tag == "a", let href = el.attr("href"), !href.isEmpty {
            if href.contains("://") || href.hasPrefix("mailto:") {
                open = "<a href=\"\(href.replacingOccurrences(of: "\"", with: "%22"))\">"
            } else {
                var target = epub.resolve(href, from: doc)
                if let h = href.firstIndex(of: "#") { target += href[h...] }
                emit("<a "); filepos(target); emit(">")
            }
            close = "</a>"
        }
        var wrapOpen = "", wrapClose = ""
        if style.italic == true, !Self.italicTags.contains(tag) { wrapOpen += "<i>"; wrapClose = "</i>" + wrapClose }
        if style.bold == true, !Self.boldTags.contains(tag) { wrapOpen += "<b>"; wrapClose = "</b>" + wrapClose }
        if style.underline == true, tag != "u" { wrapOpen += "<u>"; wrapClose = "</u>" + wrapClose }

        emit(open + wrapOpen)
        for c in el.children ?? [] { walk(c, doc) }
        emit(wrapClose + close)
    }

    func image(_ src: String?, _ doc: String) {
        guard let src, !src.hasPrefix("data:") else { return }
        let path = epub.resolve(src, from: doc)
        if imageIndex[path] == nil {
            guard let d = epub.zip.read(path), let jpg = ImageUtil.kindleJPEG(d) else { return }
            imageData.append(jpg)
            imageIndex[path] = imageBase + imageData.count - 1
        }
        emit("<img recindex=\"\(String(format: "%05d", imageIndex[path]!))\" />")
    }

    func patch(_ text: inout Data) {
        for (at, target) in patches {
            let base = target.split(separator: "#", maxSplits: 1).first.map(String.init) ?? target
            let pos = anchors[target] ?? anchors[base] ?? 0
            let digits = String(format: "%010d", pos)
            text.replaceSubrange((text.startIndex + at)..<(text.startIndex + at + 10), with: Data(digits.utf8))
        }
    }
}
