import Foundation

/// Converts a DRM-free KFX book (e.g. a Send-to-Kindle personal document) back into an EPUB 3.
///
/// Covers what reflowable books use: sections/storylines, paragraphs and headings, inline style events
/// (italic, bold, links…), named styles → CSS, lists, JPEG/PNG/GIF images, anchors and the table of contents.
/// JPEG XR images can't be decoded on macOS and are left out.
public enum KFXConverter {
    public struct Result {
        public var meta: BookMetadata
        public var skippedImages: Int
    }

    @discardableResult
    public static func convert(_ src: URL, to dest: URL) throws -> Result {
        try convert(KFXContainer(url: src), fallbackTitle: FileNaming.titleFromFilename(src), to: dest)
    }

    public static func metadata(_ c: KFXContainer, fallbackTitle: String) -> BookMetadata {
        var title: String?, authors: [String] = [], lang: String?, publisher: String?, desc: String?, date: String?
        for cat in c.all("$490").first?.1["$491"]?.list ?? [] {
            for item in cat["$258"]?.list ?? [] {
                guard let key = item["$492"]?.text, let v = item["$307"]?.text, !v.isEmpty else { continue }
                switch key {
                case "title": title = v
                case "author": authors.append(v)
                case "language": lang = v
                case "publisher": publisher = v
                case "description": desc = v
                case "publication_date": date = v   // issue_date is when it was sent to the Kindle
                default: break
                }
            }
        }
        var m = BookMetadata(title: title ?? fallbackTitle)
        m.authors = authors.flatMap { $0.components(separatedBy: " & ") }.map { $0.trimmingCharacters(in: .whitespaces) }
        m.language = lang
        m.publisher = publisher
        m.summary = desc.map(HTMLText.strip)
        m.published = date.map { String($0.prefix(10)) }
        return m.cleaned()
    }

    static func coverResource(_ c: KFXContainer) -> String? {
        for cat in c.all("$490").first?.1["$491"]?.list ?? [] {
            for item in cat["$258"]?.list ?? [] where item["$492"]?.text == "cover_image" { return item["$307"]?.text }
        }
        return nil
    }

    public static func coverData(_ c: KFXContainer) -> Data? {
        guard let name = coverResource(c), let res = c.fragment("$164", name),
              let loc = res["$165"]?.text, let d = c.raw[loc], ImageUtil.isImage(d) else { return nil }
        return d
    }

    public static func convert(_ c: KFXContainer, fallbackTitle: String, to dest: URL) throws -> Result {
        var b = Builder(c)
        b.meta = metadata(c, fallbackTitle: fallbackTitle)
        b.run()
        try b.epub().write(to: dest, options: .atomic)
        return Result(meta: b.meta, skippedImages: b.skippedImages)
    }

    // MARK: - Builder

    struct Builder {
        let c: KFXContainer
        var meta = BookMetadata(title: "")
        var files: [(name: String, title: String, body: String)] = []
        var images: [String: (file: String, data: Data, mime: String)] = [:]   // resource name → file
        var skippedImages = 0
        var targets: Set<Int> = []           // eids that need an id attribute
        var eidFile: [Int: String] = [:]     // eid → xhtml file it landed in
        var currentFile = ""
        var css: [String: String] = [:]      // style name → declarations
        var lang = "en"
        var headings: [(level: Int, text: String, file: String, eid: Int)] = []
        /// Style name → heading level, for books that don't mark headings semantically (large-font styles).
        var visualHeadings: [String: Int] = [:]
        /// First line of text in each file (last-resort TOC).
        var openings: [(text: String, file: String, eid: Int)] = []

        init(_ c: KFXContainer) { self.c = c }

        mutating func run() {
            lang = meta.language ?? "en"
            for (_, a) in c.all("$266") { if let e = a["$183"]?["$155"]?.int { targets.insert(e) } }
            for nav in navContainers() { collectTargets(nav["$247"]?.list ?? []) }
            for (name, s) in c.all("$157") { css[name] = Self.declarations(s) }
            if !c.all("$259").contains(where: { Self.contains($0.1, key: "$790") }) {
                for (name, s) in c.all("$157") {
                    guard let size = s["$16"]?["$307"]?.number, ["$505", "$308"].contains(s["$16"]?["$306"]?.text ?? "") else { continue }
                    if size >= 1.6 { visualHeadings[name] = 1 } else if size >= 1.3 { visualHeadings[name] = 2 }
                }
            }

            var sections: [String] = []
            for ro in (c.all("$538").first?.1 ?? c.all("$258").first?.1)?["$169"]?.list ?? [] {
                for s in ro["$170"]?.list ?? [] { if let n = s.text, !sections.contains(n) { sections.append(n) } }
            }
            if sections.isEmpty { sections = c.order["$260"] ?? [] }

            for (i, name) in sections.enumerated() {
                guard let section = c.fragment("$260", name) else { continue }
                let templates = section["$141"]?.list ?? []
                guard let template = templates.first(where: { $0["$171"] == nil }) ?? templates.last else { continue }
                currentFile = String(format: "part%04d.xhtml", i)
                var body = ""
                render(template, into: &body, depth: 0)
                files.append((currentFile, "", body))
            }
        }

        func navContainers() -> [Ion] {
            var out: [Ion] = []
            for ro in c.all("$389").first?.1.list ?? [] {
                for n in ro["$392"]?.list ?? [] {
                    if let name = n.text, case .symbol = n.value { if let f = c.fragment("$391", name) { out.append(f) } }
                    else { out.append(n) }
                }
            }
            return out
        }

        func navUnit(_ v: Ion) -> Ion? {
            if case .symbol(let n) = v.value { return c.fragment("$393", n) }
            return v
        }

        mutating func collectTargets(_ entries: [Ion]) {
            for e in entries.compactMap(navUnit) {
                if let eid = e["$246"]?["$155"]?.int { targets.insert(eid) }
                collectTargets(e["$247"]?.list ?? [])
            }
        }

        // MARK: Content

        func text(_ ref: Ion) -> String {
            if let s = ref.text { return s }
            guard let name = ref["name"]?.text, let i = ref["$403"]?.int,
                  let list = c.fragment("$145", name)?["$146"]?.list, i < list.count else { return "" }
            return list[i].text ?? ""
        }

        func entry(_ v: Ion) -> Ion {
            if case .symbol(let n) = v.value, let f = c.fragment("$608", n) { return f }
            return v
        }

        mutating func attrs(_ e: Ion, baseClass: String? = nil, forceID: Bool = false) -> String {
            var a = ""
            if let eid = e["$155"]?.int {
                eidFile[eid] = currentFile
                if targets.contains(eid) || forceID { a += " id=\"e\(eid)\"" }
            }
            let classes = [baseClass, e["$157"]?.text.flatMap { css[$0] != nil ? Self.cls($0) : nil }].compactMap { $0 }
            if !classes.isEmpty { a += " class=\"\(classes.joined(separator: " "))\"" }
            let inline = Self.declarations(e)
            if !inline.isEmpty { a += " style=\"\(Self.esc(inline))\"" }
            return a
        }

        mutating func render(_ raw: Ion, into out: inout String, depth: Int) {
            guard depth < 40 else { return }
            let e = entry(raw)
            if let s = e.text { out += Self.esc(s); return }
            let type = e["$159"]?.text ?? "$270"
            let children = e["$146"]?.list ?? []

            switch type {
            case "$271":
                guard let img = image(e["$175"]?.text) else { _ = attrs(e); return }
                let alt = Self.esc(e["$584"]?.text ?? "")
                out += "<div\(attrs(e, baseClass: "img"))><img src=\"\(img)\" alt=\"\(alt)\"/></div>\n"

            case "$276":
                let style = e["$100"]?.text ?? "$340"
                let tag = ["$343", "$344", "$345", "$346", "$347", "$796"].contains(style) ? "ol" : "ul"
                out += "<\(tag)\(attrs(e))>\n"
                for ch in children { render(ch, into: &out, depth: depth + 1) }
                out += "</\(tag)>\n"

            case "$277":
                out += "<li\(attrs(e))>"
                if let t = e["$145"] { out += inline(text(t), events: e["$142"]?.list ?? []) }
                for ch in children { render(ch, into: &out, depth: depth + 1) }
                out += "</li>\n"

            case "$269" where e["$145"] != nil:
                let t = text(e["$145"]!)
                var level = e["$790"]?.int ?? (isHeadingStyle(e) ? 2 : 0)
                if level == 0, let st = e["$157"]?.text, let v = visualHeadings[st], t.count <= 120 { level = v }
                let tag = level > 0 ? "h\(min(level, 6))" : "p"
                if level > 0, let eid = e["$155"]?.int, !t.trimmingCharacters(in: .whitespaces).isEmpty {
                    headings.append((level, t, currentFile, eid))
                }
                var first = false
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, openings.last?.file != currentFile, let eid = e["$155"]?.int {
                    openings.append((trimmed, currentFile, eid)); first = true
                }
                out += "<\(tag)\(attrs(e, forceID: level > 0 || first))>" + inline(t, events: e["$142"]?.list ?? [])
                for ch in children { render(ch, into: &out, depth: depth + 1) }
                out += "</\(tag)>\n"

            default:
                let a = attrs(e)
                var inner = ""
                for ch in children { render(ch, into: &inner, depth: depth + 1) }
                if let story = e["$176"]?.text, let s = c.fragment("$259", story) {
                    if let eid = s["$155"]?.int { eidFile[eid] = currentFile }
                    for ch in s["$146"]?.list ?? [] { render(ch, into: &inner, depth: depth + 1) }
                }
                if depth == 0 && a.isEmpty { out += inner } else { out += "<div\(a)>\n\(inner)</div>\n" }
            }
        }

        static func contains(_ v: Ion, key: String) -> Bool {
            switch v.value {
            case .structure(let s): return s[key] != nil || s.values.contains { contains($0, key: key) }
            case .list(let l), .sexp(let l): return l.contains { contains($0, key: key) }
            default: return false
            }
        }

        func isHeadingStyle(_ e: Ion) -> Bool {
            guard let s = e["$157"]?.text, let st = c.fragment("$157", s) else { return false }
            return st["$761"]?.list.contains { $0.text == "$760" } == true
        }

        /// Text with style events applied. Each segment gets its own complete set of wrappers, so
        /// overlapping events always yield well-formed markup.
        func inline(_ s: String, events: [Ion]) -> String {
            let chars = Array(s.unicodeScalars)
            guard !events.isEmpty else { return Self.esc(s) }
            struct Ev { let start: Int, end: Int, open: String, close: String }
            var evs: [Ev] = []
            for ev in events {
                let start = max(0, ev["$143"]?.int ?? 0), end = min(chars.count, start + (ev["$144"]?.int ?? 0))
                guard end > start else { continue }
                var open = "", close = ""
                if let link = ev["$179"]?.text, let href = href(link) { open += "<a href=\"\(Self.esc(href))\">"; close = "</a>" + close }
                var decl = Self.declarations(ev)
                if let st = ev["$157"]?.text, let named = css[st] { decl = named + decl }
                if decl.contains("font-style: italic") { open += "<i>"; close = "</i>" + close }
                if decl.contains("font-weight: bold") || decl.contains("font-weight: 600") { open += "<b>"; close = "</b>" + close }
                if decl.contains("vertical-align: super") { open += "<sup>"; close = "</sup>" + close }
                else if decl.contains("vertical-align: sub") { open += "<sub>"; close = "</sub>" + close }
                if let st = ev["$157"]?.text, css[st] != nil { open += "<span class=\"\(Self.cls(st))\">"; close = "</span>" + close }
                if !open.isEmpty { evs.append(Ev(start: start, end: end, open: open, close: close)) }
            }
            evs.sort { ($0.start, -$0.end) < ($1.start, -$1.end) }
            var cuts = Set([0, chars.count])
            for e in evs { cuts.insert(e.start); cuts.insert(e.end) }
            let points = cuts.sorted()
            var out = ""
            for (a, z) in zip(points, points.dropFirst()) {
                var seg = String(String.UnicodeScalarView(chars[a..<z]))
                seg = Self.esc(seg)
                let active = evs.filter { $0.start <= a && $0.end >= z }
                out += active.map(\.open).joined() + seg + active.reversed().map(\.close).joined()
            }
            return out
        }

        func href(_ anchor: String) -> String? {
            guard let a = c.fragment("$266", anchor) else { return nil }
            if let uri = a["$186"]?.text { return uri }
            guard let eid = a["$183"]?["$155"]?.int else { return nil }
            return "#@eid\(eid)@"   // resolved once every file is rendered
        }

        mutating func image(_ name: String?) -> String? {
            guard let name else { return nil }
            if let i = images[name] { return i.file }
            guard let res = c.fragment("$164", name), let loc = res["$165"]?.text, let data = c.raw[loc] else { return nil }
            let fmt = res["$161"]?.text
            let (ext, mime): (String, String)
            switch fmt {
            case "$285": (ext, mime) = ("jpg", "image/jpeg")
            case "$284": (ext, mime) = ("png", "image/png")
            case "$286": (ext, mime) = ("gif", "image/gif")
            default:
                if ImageUtil.isImage(data), let jpg = ImageUtil.jpeg(data, maxPixel: 4000, quality: 0.9) {
                    let file = "images/\(images.count + 1).jpg"
                    images[name] = (file, jpg, "image/jpeg")
                    return file
                }
                skippedImages += 1
                return nil
            }
            let file = "images/\(images.count + 1).\(ext)"
            images[name] = (file, data, mime)
            return file
        }

        // MARK: Styles

        static func cls(_ s: String) -> String { "k" + s.replacingOccurrences(of: "$", with: "_") }

        static let enums: [String: (String, [String: String])] = [
            "$12": ("font-style", ["$382": "italic", "$350": "normal", "$381": "oblique"]),
            "$13": ("font-weight", ["$361": "bold", "$363": "900", "$357": "300", "$359": "500", "$350": "normal", "$360": "600", "$355": "100", "$362": "800", "$356": "200"]),
            "$34": ("text-align", ["$320": "center", "$321": "justify", "$59": "left", "$61": "right", "$680": "start", "$681": "end"]),
            "$41": ("text-transform", ["$373": "lowercase", "$349": "none", "$374": "capitalize", "$372": "uppercase"]),
            "$583": ("font-variant", ["$349": "normal", "$369": "small-caps"]),
            "$23": ("text-decoration", ["$328": "underline", "$349": "none"]),
            "$27": ("text-decoration", ["$328": "line-through", "$349": "none"]),
            "$44": ("vertical-align", ["$370": "super", "$371": "sub", "$350": "baseline", "$58": "top", "$60": "bottom", "$320": "middle"]),
            "$127": ("hyphens", ["$383": "auto", "$384": "manual", "$349": "none"]),
            "$788": ("page-break-after", ["$352": "always", "$383": "auto", "$353": "avoid"]),
            "$789": ("page-break-before", ["$352": "always", "$383": "auto", "$353": "avoid"]),
            "$133": ("page-break-after", ["$352": "always", "$383": "auto", "$353": "avoid"]),
            "$134": ("page-break-before", ["$352": "always", "$383": "auto", "$353": "avoid"]),
            "$628": ("clear", ["$59": "left", "$61": "right", "$421": "both", "$349": "none"]),
            "$580": ("text-align", ["$320": "center", "$59": "left", "$61": "right"]),
        ]
        static let lengths: [String: String] = [
            "$16": "font-size", "$36": "text-indent", "$42": "line-height", "$32": "letter-spacing", "$33": "word-spacing",
            "$47": "margin-top", "$48": "margin-left", "$49": "margin-bottom", "$50": "margin-right",
            "$52": "padding-top", "$53": "padding-left", "$54": "padding-bottom", "$55": "padding-right",
            "$56": "width", "$57": "height", "$65": "max-width", "$64": "max-height",
        ]
        static let units: [String: String] = [
            "$308": "em", "$309": "ex", "$310": "lh", "$314": "%", "$318": "pt", "$319": "px", "$505": "rem",
            "$315": "cm", "$316": "mm", "$317": "in", "$506": "ch", "$311": "vw", "$312": "vh",
        ]

        static func length(_ v: Ion) -> String? {
            if let n = v.number { return n == 0 ? "0" : fmt(n) }
            guard var n = v["$307"]?.number, var unit = v["$306"]?.text.flatMap({ units[$0] }) else { return nil }
            if unit == "lh" { n *= 1.2; unit = "em" }   // line-height units aren't widely supported
            return n == 0 ? "0" : fmt(n) + unit
        }

        static func fmt(_ n: Double) -> String {
            let r = (n * 1000).rounded() / 1000
            return r == r.rounded() ? String(Int(r)) : String(r)
        }

        static func color(_ v: Ion) -> String? {
            guard let n = v.int else { return nil }
            return String(format: "#%06x", n & 0xFFFFFF)
        }

        static func declarations(_ s: Ion) -> String {
            var d: [String] = []
            for (k, v) in s.fields.sorted(by: { $0.key < $1.key }) {
                if let (prop, map) = enums[k], let sym = v.text, let val = map[sym] { d.append("\(prop): \(val)") }
                else if let prop = lengths[k], let val = length(v) { d.append("\(prop): \(val)") }
                else if k == "$19", let col = color(v) { d.append("color: \(col)") }
                else if k == "$21", let col = color(v) { d.append("background-color: \(col)") }
                else if k == "$11", let fam = v.text {
                    if fam.contains("sans-serif") { d.append("font-family: sans-serif") }
                    else if fam.contains("monospace") || fam.contains("courier") { d.append("font-family: monospace") }
                }
            }
            return d.isEmpty ? "" : d.joined(separator: "; ") + ";"
        }

        // MARK: Output

        static func esc(_ s: String) -> String {
            var o = ""
            o.reserveCapacity(s.utf8.count)
            for u in s.unicodeScalars {
                switch u {
                case "&": o += "&amp;"
                case "<": o += "&lt;"
                case ">": o += "&gt;"
                case "\"": o += "&quot;"
                default:
                    let v = u.value
                    if v == 0x9 || v == 0xA || v == 0xD || (v >= 0x20 && v < 0xD800) || (v >= 0xE000 && v < 0xFFFE) || v >= 0x10000 {
                        o.unicodeScalars.append(u)
                    }
                }
            }
            return o
        }

        func resolve(_ html: String) -> String {
            guard html.contains("#@eid") else { return html }
            var out = "", rest = Substring(html)
            while let r = rest.range(of: "#@eid") {
                out += rest[..<r.lowerBound]
                rest = rest[r.upperBound...]
                guard let end = rest.firstIndex(of: "@"), let eid = Int(rest[..<end]) else { out += "#"; continue }
                rest = rest[rest.index(after: end)...]
                out += (eidFile[eid] ?? "") + "#e\(eid)"
            }
            return out + rest
        }

        func xhtml(title: String, body: String) -> String {
            """
            <?xml version="1.0" encoding="utf-8"?>
            <!DOCTYPE html>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="\(Self.esc(lang))" xml:lang="\(Self.esc(lang))">
            <head><meta charset="utf-8"/><title>\(Self.esc(title))</title><link rel="stylesheet" type="text/css" href="style.css"/></head>
            <body>
            \(body)</body>
            </html>
            """
        }

        func navList(_ entries: [Ion]) -> String {
            var o = ""
            for e in entries.compactMap(navUnit) {
                let label = Self.esc(e["$241"]?["$244"]?.text ?? "")
                let kids = navList(e["$247"]?.list ?? [])
                var link = "<span>\(label)</span>"
                if let eid = e["$246"]?["$155"]?.int, let f = eidFile[eid] { link = "<a href=\"\(f)#e\(eid)\">\(label)</a>" }
                o += "<li>\(link)\(kids.isEmpty ? "" : "\n<ol>\n\(kids)</ol>")</li>\n"
            }
            return o
        }

        func tocEntries() -> [Ion] {
            navContainers().first(where: { $0["$235"]?.text == "$212" })?["$247"]?.list ?? []
        }

        func epub() -> Data {
            let z = ZipWriter()
            z.add("mimetype", Data("application/epub+zip".utf8), store: true)
            z.add("META-INF/container.xml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """.utf8))

            var style = "body { font-family: serif; line-height: 1.3; }\np { margin: 0; text-indent: 0; }\ndiv.img { text-align: center; }\nimg { max-width: 100%; height: auto; }\n"
            for name in css.keys.sorted() where !css[name]!.isEmpty { style += ".\(Self.cls(name)) { \(css[name]!) }\n" }
            z.add("OEBPS/style.css", Data(style.utf8))

            var manifest = "<item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>\n<item id=\"css\" href=\"style.css\" media-type=\"text/css\"/>\n"
            var spine = ""
            for (i, f) in files.enumerated() {
                z.add("OEBPS/\(f.name)", Data(xhtml(title: meta.title, body: resolve(f.body)).utf8))
                manifest += "<item id=\"p\(i)\" href=\"\(f.name)\" media-type=\"application/xhtml+xml\"/>\n"
                spine += "<itemref idref=\"p\(i)\"/>\n"
            }
            let coverName = coverResource(c)
            var coverID: String?
            for (n, (name, img)) in images.sorted(by: { $0.value.file < $1.value.file }).enumerated() {
                z.add("OEBPS/\(img.file)", img.data)
                let isCover = name == coverName
                if isCover { coverID = "img\(n)" }
                manifest += "<item id=\"img\(n)\" href=\"\(img.file)\" media-type=\"\(img.mime)\"\(isCover ? " properties=\"cover-image\"" : "")/>\n"
            }
            if coverID == nil, let name = coverName, let res = c.fragment("$164", name), let loc = res["$165"]?.text,
               let d = c.raw[loc], let jpg = ImageUtil.jpeg(d, maxPixel: 2000, quality: 0.9) {
                z.add("OEBPS/images/cover.jpg", jpg)
                coverID = "cover"
                manifest += "<item id=\"cover\" href=\"images/cover.jpg\" media-type=\"image/jpeg\" properties=\"cover-image\"/>\n"
            }

            let entries = tocEntries()
            var toc = entries.count > 1 || headings.isEmpty ? navList(entries) : ""
            if headings.count < 4, entries.count < 4, openings.count >= 4,
               Double(openings.filter { $0.text.count <= 120 }.count) >= 0.7 * Double(openings.count) {
                // Neither a TOC nor headings: each part's opening line is usually its chapter title.
                toc = ""
                for o in openings {
                    let label = o.text.count > 90 ? String(o.text.prefix(88)) + "…" : o.text
                    toc += "<li><a href=\"\(o.file)#e\(o.eid)\">\(Self.esc(label))</a></li>\n"
                }
            }
            if toc.isEmpty, !headings.isEmpty {
                // The KFX has no real TOC (common for Send-to-Kindle documents): use the headings.
                let top = headings.map(\.level).min() ?? 1
                for h in headings where h.level <= top + 1 {
                    toc += "<li><a href=\"\(h.file)#e\(h.eid)\">\(Self.esc(h.text))</a></li>\n"
                }
            }
            if toc.isEmpty { toc = files.first.map { "<li><a href=\"\($0.name)\">\(Self.esc(meta.title))</a></li>\n" } ?? "" }
            z.add("OEBPS/nav.xhtml", Data(xhtml(title: "Contents", body: "<nav epub:type=\"toc\" id=\"toc\"><h1>Contents</h1>\n<ol>\n\(toc)</ol></nav>\n").utf8))

            let m = meta
            var md = "<dc:identifier id=\"uid\">urn:uuid:\(UUID().uuidString.lowercased())</dc:identifier>\n"
            md += "<dc:title>\(Self.esc(m.title))</dc:title>\n<dc:language>\(Self.esc(lang))</dc:language>\n"
            for a in m.authors { md += "<dc:creator>\(Self.esc(a))</dc:creator>\n" }
            if let p = m.publisher { md += "<dc:publisher>\(Self.esc(p))</dc:publisher>\n" }
            if let d = m.summary { md += "<dc:description>\(Self.esc(d))</dc:description>\n" }
            if let d = m.published { md += "<dc:date>\(Self.esc(d))</dc:date>\n" }
            if let coverID { md += "<meta name=\"cover\" content=\"\(coverID)\"/>\n" }
            let stamp = ISO8601DateFormatter().string(from: Date())
            md += "<meta property=\"dcterms:modified\">\(stamp.prefix(19))Z</meta>\n"
            z.add("OEBPS/content.opf", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            \(md)</metadata>
            <manifest>
            \(manifest)</manifest>
            <spine>
            \(spine)</spine>
            </package>
            """.utf8))
            return z.finish()
        }
    }
}
