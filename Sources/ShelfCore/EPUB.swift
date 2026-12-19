import Foundation

let dcNS = "http://purl.org/dc/elements/1.1/"
let opfNS = "http://www.idpf.org/2007/opf"

extension XMLElement {
    func kids(_ local: String) -> [XMLElement] {
        (children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName == local }
    }
    func kid(_ local: String) -> XMLElement? { kids(local).first }
    func descendants(_ local: String) -> [XMLElement] {
        var out: [XMLElement] = []
        for c in (children ?? []).compactMap({ $0 as? XMLElement }) {
            if c.localName == local { out.append(c) }
            out.append(contentsOf: c.descendants(local))
        }
        return out
    }
    /// Attribute by local name, ignoring any namespace prefix.
    func attr(_ local: String) -> String? {
        if let a = attribute(forName: local)?.stringValue { return a }
        return attributes?.first { $0.localName == local || $0.name?.hasSuffix(":" + local) == true }?.stringValue
    }
    var text: String { (stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
}

public final class EPUB {
    public struct Item { public let id: String; public let href: String; public let path: String; public let mediaType: String; public let properties: String }
    public struct TOCEntry { public let title: String; public let path: String; public let level: Int }

    public let zip: ZipArchive
    public let opfPath: String
    public let opf: XMLDocument
    public private(set) var manifest: [String: Item] = [:]
    public private(set) var spine: [Item] = []
    var metadataElement: XMLElement?

    public convenience init(url: URL) throws { try self.init(zip: ZipArchive(url: url)) }

    public init(zip: ZipArchive) throws {
        self.zip = zip
        guard let container = zip.read("META-INF/container.xml") else { throw ShelfError("EPUB is missing container.xml") }
        let cdoc = try XMLDocument(data: container, options: [.nodeLoadExternalEntitiesNever])
        guard let rootfile = cdoc.rootElement()?.descendants("rootfile").first?.attr("full-path") else {
            throw ShelfError("EPUB container has no rootfile")
        }
        opfPath = rootfile
        guard let opfData = zip.read(rootfile) else { throw ShelfError("EPUB package file missing") }
        opf = try XMLDocument(data: opfData, options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace])
        guard let root = opf.rootElement() else { throw ShelfError("EPUB package file empty") }
        metadataElement = root.kid("metadata")
        for item in root.kid("manifest")?.kids("item") ?? [] {
            guard let id = item.attr("id"), let href = item.attr("href") else { continue }
            manifest[id] = Item(id: id, href: href, path: resolve(href, from: opfPath), mediaType: item.attr("media-type") ?? "",
                                properties: item.attr("properties") ?? "")
        }
        spine = (root.kid("spine")?.kids("itemref") ?? []).compactMap { manifest[$0.attr("idref") ?? ""] }
    }

    public var isEPUB3: Bool { (opf.rootElement()?.attr("version") ?? "").hasPrefix("3") }

    /// Resolves an href relative to a document path inside the archive. Strips the fragment.
    public func resolve(_ href: String, from docPath: String) -> String {
        var h = href
        if let hash = h.firstIndex(of: "#") { h = String(h[..<hash]) }
        h = h.removingPercentEncoding ?? h
        if h.isEmpty { return docPath }
        var parts = h.hasPrefix("/") ? [] : docPath.split(separator: "/").dropLast().map(String.init)
        for comp in h.split(separator: "/") {
            if comp == ".." { if !parts.isEmpty { parts.removeLast() } }
            else if comp != "." { parts.append(String(comp)) }
        }
        return parts.joined(separator: "/")
    }

    // MARK: Metadata

    private func metaChildren(_ local: String) -> [XMLElement] { metadataElement?.kids(local) ?? [] }

    private func refines(_ id: String?, _ property: String) -> String? {
        guard let id else { return nil }
        return metaChildren("meta").first { $0.attr("refines") == "#" + id && $0.attr("property") == property }?.text
    }

    private func namedMeta(_ name: String) -> String? {
        metaChildren("meta").first { $0.attr("name") == name }?.attr("content")
    }

    public func metadata() -> BookMetadata {
        let title = metaChildren("title").map(\.text).first { !$0.isEmpty } ?? ""
        let creators = metaChildren("creator")
        var authors = creators.filter { c in
            let role = c.attr("role") ?? refines(c.attr("id"), "role")
            return role == nil || role == "aut"
        }.map(\.text).filter { !$0.isEmpty }
        if authors.isEmpty { authors = creators.map(\.text).filter { !$0.isEmpty } }

        var m = BookMetadata(title: title, authors: authors)
        m.publisher = metaChildren("publisher").first?.text
        if let d = metaChildren("date").first?.text, !d.isEmpty { m.published = String(d.prefix(10)) }
        m.language = metaChildren("language").first?.text
        m.summary = metaChildren("description").first.map { HTMLText.strip($0.stringValue ?? "") }
        m.tags = metaChildren("subject").map(\.text).filter { !$0.isEmpty }
        for ident in metaChildren("identifier") {
            let v = ident.text, scheme = ident.attr("scheme")?.lowercased()
            let digits = v.lowercased().replacingOccurrences(of: "urn:isbn:", with: "").filter { $0.isNumber || $0 == "x" || $0 == "X" }
            if scheme == "isbn" || v.lowercased().hasPrefix("urn:isbn:") || ((digits.count == 13 || digits.count == 10) && digits.count == v.filter({ $0 != "-" && $0 != " " }).count) {
                m.isbn = digits.uppercased(); break
            }
        }
        if let s = namedMeta("calibre:series") {
            m.series = s
            m.seriesIndex = namedMeta("calibre:series_index").flatMap(Double.init)
        } else if let c = metaChildren("meta").first(where: { $0.attr("property") == "belongs-to-collection" }) {
            m.series = c.text
            m.seriesIndex = refines(c.attr("id"), "group-position").flatMap(Double.init)
        }
        return m.cleaned()
    }

    public var coverItem: Item? {
        if let i = manifest.values.first(where: { $0.properties.split(separator: " ").contains("cover-image") }) { return i }
        if let id = namedMeta("cover"), let i = manifest[id], i.mediaType.hasPrefix("image/") { return i }
        if let id = namedMeta("cover"), let i = manifest.values.first(where: { $0.href == id && $0.mediaType.hasPrefix("image/") }) { return i }
        let images = manifest.values.filter { $0.mediaType.hasPrefix("image/") }
        return images.first { $0.id.lowercased().contains("cover") || $0.href.lowercased().contains("cover") }
    }

    public func coverData() -> Data? {
        if let item = coverItem, let d = zip.read(item.path) { return d }
        // EPUB2 guide → cover page → first image
        if let ref = opf.rootElement()?.kid("guide")?.kids("reference").first(where: { $0.attr("type") == "cover" }),
           let href = ref.attr("href") {
            let page = resolve(href, from: opfPath)
            if let html = zip.read(page).flatMap({ String(data: $0, encoding: .utf8) }),
               let src = firstMatch(#"(?:src|xlink:href)\s*=\s*["']([^"']+)["']"#, in: html) {
                return zip.read(resolve(src, from: page))
            }
        }
        return nil
    }

    // MARK: Navigation

    public func tableOfContents() -> [TOCEntry] {
        if let nav = manifest.values.first(where: { $0.properties.split(separator: " ").contains("nav") }),
           let d = zip.read(nav.path), let doc = try? XMLDocument(data: HTMLText.fixEntities(d), options: [.nodeLoadExternalEntitiesNever]) {
            let navs = doc.rootElement()?.descendants("nav") ?? []
            if let toc = navs.first(where: { $0.attr("type") == "toc" }) ?? navs.first, let ol = toc.descendants("ol").first {
                var out: [TOCEntry] = []
                func walk(_ ol: XMLElement, _ level: Int) {
                    for li in ol.kids("li") {
                        if let a = li.kid("a") ?? li.descendants("a").first, let href = a.attr("href") {
                            let t = (a.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty { out.append(TOCEntry(title: t, path: joinFragment(resolve(href, from: nav.path), href), level: level)) }
                        }
                        if let sub = li.kid("ol") { walk(sub, level + 1) }
                    }
                }
                walk(ol, 0)
                if !out.isEmpty { return out }
            }
        }
        let ncxID = opf.rootElement()?.kid("spine")?.attr("toc")
        let ncx = ncxID.flatMap { manifest[$0] } ?? manifest.values.first { $0.mediaType == "application/x-dtbncx+xml" }
        guard let ncx, let d = zip.read(ncx.path), let doc = try? XMLDocument(data: d, options: [.nodeLoadExternalEntitiesNever]),
              let map = doc.rootElement()?.kid("navMap") else { return [] }
        var out: [TOCEntry] = []
        func walk(_ el: XMLElement, _ level: Int) {
            for np in el.kids("navPoint") {
                let t = np.kid("navLabel")?.kid("text")?.text ?? ""
                if let src = np.kid("content")?.attr("src"), !t.isEmpty {
                    out.append(TOCEntry(title: t, path: joinFragment(resolve(src, from: ncx.path), src), level: level))
                }
                walk(np, level + 1)
            }
        }
        walk(map, 0)
        return out
    }

    private func joinFragment(_ path: String, _ href: String) -> String {
        guard let i = href.firstIndex(of: "#") else { return path }
        return path + href[i...]
    }

    // MARK: Writing

    /// Rewrites the package metadata (and optionally the cover) into a new EPUB at `url`.
    public func write(_ meta: BookMetadata, cover: Data?, to url: URL) throws {
        guard let md = metadataElement else { throw ShelfError("EPUB has no metadata block") }
        let ns = Dictionary(uniqueKeysWithValues: allNamespaces(md).map { ($0.uri, $0.prefix) })
        let dc = ns[dcNS] ?? "dc"
        if ns[dcNS] == nil { md.addNamespace(XMLNode.namespace(withName: "dc", stringValue: dcNS) as! XMLNode) }
        let opfPrefix = ns[opfNS].flatMap { $0.isEmpty ? nil : $0 }

        let managed: Set<String> = ["title", "creator", "publisher", "date", "language", "description", "subject"]
        var removedIDs = Set<String>()
        for el in md.children?.compactMap({ $0 as? XMLElement }) ?? [] {
            let isDC = el.uri == dcNS || el.name?.hasPrefix(dc + ":") == true
            let isSeries = ["calibre:series", "calibre:series_index"].contains(el.attr("name") ?? "")
                || el.attr("property") == "belongs-to-collection"
            if (isDC && managed.contains(el.localName ?? "")) || isSeries {
                if let id = el.attr("id") { removedIDs.insert("#" + id) }
                el.detach()
            }
        }
        for el in md.kids("meta") where removedIDs.contains(el.attr("refines") ?? "") { el.detach() }
        if meta.isbn != nil {
            for el in md.kids("identifier") where (el.attr("scheme")?.lowercased() == "isbn" || el.text.lowercased().hasPrefix("urn:isbn")) { el.detach() }
        }

        func add(_ name: String, _ value: String?, attrs: [(String, String)] = []) {
            guard let value, !value.isEmpty else { return }
            let el = XMLElement(name: name, stringValue: value)
            for (k, v) in attrs { el.addAttribute(XMLNode.attribute(withName: k, stringValue: v) as! XMLNode) }
            md.addChild(el)
        }
        add("\(dc):title", meta.title)
        for a in meta.authors { add("\(dc):creator", a, attrs: (!isEPUB3 && opfPrefix != nil) ? [("\(opfPrefix!):role", "aut")] : []) }
        add("\(dc):publisher", meta.publisher)
        add("\(dc):date", meta.published)
        add("\(dc):language", meta.language ?? "en")
        add("\(dc):description", meta.summary)
        for t in meta.tags { add("\(dc):subject", t) }
        if let isbn = meta.isbn { add("\(dc):identifier", "urn:isbn:\(isbn)") }
        if let s = meta.series {
            let n = XMLElement(name: "meta"); n.setAttributesWith(["name": "calibre:series", "content": s]); md.addChild(n)
            if let i = meta.seriesIndex {
                let n2 = XMLElement(name: "meta"); n2.setAttributesWith(["name": "calibre:series_index", "content": formatIndex(i)]); md.addChild(n2)
            }
        }

        var replacing: [String: Data] = [:]
        var adding: [(String, Data)] = []
        if let cover {
            if let item = coverItem {
                let png = item.mediaType == "image/png"
                if let d = png ? ImageUtil.png(cover) : ImageUtil.jpeg(cover, maxPixel: 1600) { replacing[item.path] = d }
            } else if let jpg = ImageUtil.jpeg(cover, maxPixel: 1600), let manifestEl = opf.rootElement()?.kid("manifest") {
                let href = "shelf-cover.jpg"
                let item = XMLElement(name: "item")
                var attrs = ["id": "shelf-cover", "href": href, "media-type": "image/jpeg"]
                if isEPUB3 { attrs["properties"] = "cover-image" }
                item.setAttributesWith(attrs)
                manifestEl.addChild(item)
                let m = XMLElement(name: "meta"); m.setAttributesWith(["name": "cover", "content": "shelf-cover"]); md.addChild(m)
                adding.append((resolve(href, from: opfPath), jpg))
            }
        }
        opf.characterEncoding = "UTF-8"
        replacing[opfPath] = opf.xmlData(options: [.nodePreserveWhitespace])
        try ZipArchive.rewrite(zip, replacing: replacing, adding: adding, to: url)
    }

    private func allNamespaces(_ el: XMLElement) -> [(uri: String, prefix: String)] {
        var out: [(String, String)] = []
        var node: XMLNode? = el
        while let n = node as? XMLElement {
            for ns in n.namespaces ?? [] { out.append((ns.stringValue ?? "", ns.name ?? "")) }
            node = n.parent
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.0).inserted }
    }
}

func formatIndex(_ d: Double) -> String { d == d.rounded() ? String(Int(d)) : String(d) }

func firstMatch(_ pattern: String, in s: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
          let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
          let r = Range(m.range(at: 1), in: s) else { return nil }
    return String(s[r])
}

enum HTMLText {
    static func strip(_ html: String) -> String {
        var s = html.replacingOccurrences(of: #"<br\s*/?>|</p>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = decodeEntities(s)
        s = s.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = s
        for (k, v) in ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&nbsp;": " "] {
            out = out.replacingOccurrences(of: k, with: v)
        }
        let re = try! NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);")
        for m in re.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            guard let r = Range(m.range, in: out), let numR = Range(m.range(at: 2), in: out) else { continue }
            let hex = m.range(at: 1).length > 0
            if let v = UInt32(out[numR], radix: hex ? 16 : 10), let u = Unicode.Scalar(v) { out.replaceSubrange(r, with: String(u)) }
        }
        return out
    }

    static let entities: [String: Int] = [
        "nbsp": 160, "mdash": 8212, "ndash": 8211, "hellip": 8230, "lsquo": 8216, "rsquo": 8217, "ldquo": 8220,
        "rdquo": 8221, "copy": 169, "reg": 174, "trade": 8482, "shy": 173, "middot": 183, "laquo": 171, "raquo": 187,
        "bull": 8226, "deg": 176, "times": 215, "eacute": 233, "egrave": 232, "agrave": 224, "aacute": 225,
        "ouml": 246, "uuml": 252, "auml": 228, "ccedil": 231, "iacute": 237, "oacute": 243, "uacute": 250,
        "ntilde": 241, "szlig": 223, "thinsp": 8201, "ensp": 8194, "emsp": 8195, "zwnj": 8204, "zwj": 8205,
        "sect": 167, "para": 182, "dagger": 8224, "Dagger": 8225, "prime": 8242, "Prime": 8243, "frac12": 189,
        "frac14": 188, "frac34": 190, "pound": 163, "euro": 8364, "cent": 162, "yen": 165, "iexcl": 161, "iquest": 191,
    ]

    /// Replaces HTML named entities (undefined in plain XML) with numeric references.
    static func fixEntities(_ data: Data) -> Data {
        guard var s = String(data: data, encoding: .utf8), s.contains("&") else { return data }
        let re = try! NSRegularExpression(pattern: "&([A-Za-z][A-Za-z0-9]*);")
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let r = Range(m.range, in: s), let nr = Range(m.range(at: 1), in: s) else { continue }
            let name = String(s[nr])
            if ["amp", "lt", "gt", "quot", "apos"].contains(name) { continue }
            if let code = entities[name] { s.replaceSubrange(r, with: "&#\(code);") }
        }
        return Data(s.utf8)
    }
}
