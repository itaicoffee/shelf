import Foundation

public enum BookFormat: String, Codable, CaseIterable, Sendable {
    case epub, pdf, mobi, azw3, azw, txt

    public init?(url: URL) { self.init(ext: url.pathExtension) }
    public init?(ext: String) { self.init(rawValue: ext.lowercased()) }

    /// Formats a Kindle reads natively over USB.
    public var kindleNative: Bool { self != .epub }
    public var label: String { rawValue.uppercased() }
    public var isMobiFamily: Bool { self == .mobi || self == .azw3 || self == .azw }
}

public struct BookMetadata: Codable, Equatable, Hashable, Sendable {
    public var title: String
    public var authors: [String]
    public var series: String?
    public var seriesIndex: Double?
    public var publisher: String?
    public var published: String?
    public var language: String?
    public var tags: [String]
    public var summary: String?
    public var isbn: String?

    public init(title: String, authors: [String] = [], series: String? = nil, seriesIndex: Double? = nil,
                publisher: String? = nil, published: String? = nil, language: String? = nil,
                tags: [String] = [], summary: String? = nil, isbn: String? = nil) {
        self.title = title; self.authors = authors; self.series = series; self.seriesIndex = seriesIndex
        self.publisher = publisher; self.published = published; self.language = language
        self.tags = tags; self.summary = summary; self.isbn = isbn
    }

    public var authorLine: String { authors.isEmpty ? "Unknown Author" : authors.joined(separator: ", ") }
    public var primaryAuthor: String { authors.first ?? "Unknown Author" }

    /// Trims whitespace and drops empty optionals so edits compare cleanly.
    public func cleaned() -> BookMetadata {
        func c(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        var m = self
        m.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.title.isEmpty { m.title = "Untitled" }
        m.authors = authors.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        m.tags = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        m.series = c(series); m.publisher = c(publisher); m.published = c(published)
        m.language = c(language); m.summary = c(summary); m.isbn = c(isbn)
        if m.series == nil { m.seriesIndex = nil }
        return m
    }
}

public struct Book: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var meta: BookMetadata
    public var format: BookFormat
    /// Path relative to the library root.
    public var path: String
    public var fileSize: Int64
    public var addedAt: Date
    /// Bumped whenever metadata or cover change; drives Kindle re-sync.
    public var modifiedAt: Date
    public var hasCover: Bool
    public var coverVersion: Int
    /// The user wants this book on the Kindle.
    public var onKindle: Bool

    public init(id: UUID = UUID(), meta: BookMetadata, format: BookFormat, path: String, fileSize: Int64,
                addedAt: Date = Date(), hasCover: Bool, onKindle: Bool) {
        self.id = id; self.meta = meta; self.format = format; self.path = path; self.fileSize = fileSize
        self.addedAt = addedAt; self.modifiedAt = addedAt; self.hasCover = hasCover; self.coverVersion = 1
        self.onKindle = onKindle
    }

    /// Stable pseudo-ASIN used inside converted Kindle files and thumbnails.
    public var kindleKey: String { "SHELF" + id.uuidString.replacingOccurrences(of: "-", with: "").prefix(16) }
    public var matchKey: String { TitleMatch.key(meta.title) }
}

public struct LibraryDB: Codable, Sendable {
    public var version = 1
    public var books: [Book] = []
    /// IDs of books the user deleted; their copies are removed from the Kindle on next sync.
    public var tombstones: Set<UUID> = []
    /// Book IDs present on the Kindle as of the last sync.
    public var onDevice: Set<UUID> = []
    public init() {}
}

public enum TitleMatch {
    /// Lowercase, diacritic-free, alphanumeric words only.
    public static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        var out = ""
        var lastSpace = true
        for ch in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(ch) { out.unicodeScalars.append(ch); lastSpace = false }
            else if !lastSpace { out.append(" "); lastSpace = true }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// The main title, before any subtitle.
    public static func key(_ title: String) -> String {
        var t = title
        for sep in [":", " - ", " — ", "_ ", "("] {
            if let r = t.range(of: sep), r.lowerBound != t.startIndex { t = String(t[..<r.lowerBound]) }
        }
        return normalize(t)
    }

    /// Loose match between a library title and a (possibly messy) device title or filename.
    public static func matches(libraryTitle: String, deviceTitle: String) -> Bool {
        let a = key(libraryTitle), full = normalize(deviceTitle)
        guard !a.isEmpty, !full.isEmpty else { return false }
        if a == key(deviceTitle) || a == full { return true }
        guard a.count >= 6 else { return false }
        return (" " + full + " ").contains(" " + a + " ")
    }
}

public enum TitleCleaner {
    /// "Austen, Jane" → "Jane Austen" (leaves "Jr."-style suffixes alone).
    public static func author(_ a: String) -> String {
        let parts = a.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              !["jr", "jr.", "sr", "sr.", "ii", "iii", "iv", "phd", "ph.d.", "md"].contains(parts[1].lowercased()) else { return a }
        return parts[1] + " " + parts[0]
    }

    /// Undoes common download-site mangling: "Author - Title (1851) - site.tld", "Title -- Author -- ISBN -- Site", "Title_ Subtitle".
    public static func clean(_ title: String, authors: [String]) -> String {
        var t = title
        if let r = t.range(of: " -- ") { t = String(t[..<r.lowerBound]) }
        t = t.replacingOccurrences(of: #"\s*-?\s*\(?(libgen\.[a-z]+|z-lib(rary)?\.[a-z]+|Anna.s Archive)\)?\s*$"#, with: "", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: "_ ", with: ": ")
        // "Melville, Herman - Moby Dick" → strip a leading author segment.
        if let r = t.range(of: " - ") {
            let head = TitleMatch.normalize(String(t[..<r.lowerBound]))
            let isAuthor = authors.contains { a in
                let last = TitleMatch.normalize(a).split(separator: " ").last.map(String.init) ?? ""
                return !last.isEmpty && head.split(separator: " ").contains(Substring(last))
            }
            if isAuthor { t = String(t[r.upperBound...]) }
        }
        // "Moby Dick - Herman Melville" → strip a trailing author segment.
        if let r = t.range(of: " - ", options: .backwards) {
            let tail = TitleMatch.normalize(String(t[r.upperBound...])).split(separator: " ")
            let isAuthor = tail.count <= 4 && authors.contains { a in
                let last = TitleMatch.normalize(a).split(separator: " ").last.map(String.init) ?? ""
                return !last.isEmpty && tail.contains(Substring(last))
            }
            if isAuthor { t = String(t[..<r.lowerBound]) }
        }
        // A subtitle cut off mid-parenthesis by a filename limit: "Title (A Penguin Classics".
        if let open = t.range(of: " (", options: .backwards), !t[open.upperBound...].contains(")") {
            t = String(t[..<open.lowerBound])
        }
        // Trailing "(2011)" or "(2011, Publisher)" years.
        t = t.replacingOccurrences(of: #"\s*\((19|20)\d\d[^)]*\)\s*$"#, with: "", options: .regularExpression)
        t = t.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? title : t
    }
}

public enum FileNaming {
    public static func sanitize(_ s: String, max: Int = 80) -> String {
        var t = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: " -")
        t = String(t.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
        t = t.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if t.count > max { t = String(t.prefix(max)).trimmingCharacters(in: .whitespaces) }
        return t.isEmpty ? "Untitled" : t
    }

    /// Picks a free file URL in `dir`, appending " (2)", " (3)" … as needed.
    public static func unique(_ dir: URL, base: String, ext: String, ignoring: URL? = nil) -> URL {
        let fm = FileManager.default
        var n = 1
        while true {
            let name = n == 1 ? base : "\(base) (\(n))"
            let url = dir.appendingPathComponent(name).appendingPathExtension(ext)
            if url.standardizedFileURL == ignoring?.standardizedFileURL || !fm.fileExists(atPath: url.path) { return url }
            n += 1
        }
    }

    /// Turns "Middlemarch_B0ABCDEFGHIJKL" or "Notes-cdeKey_0123ABCD…" (Send-to-Kindle names) into a readable title.
    public static func titleFromFilename(_ url: URL) -> String {
        var t = url.deletingPathExtension().lastPathComponent
        if let r = t.range(of: #"(-cdeKey)?_[A-Z0-9]{10,}$"#, options: .regularExpression) { t.removeSubrange(r) }
        t = t.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "Untitled" : t
    }
}

extension Data {
    func u8(_ o: Int) -> UInt8 { self[startIndex + o] }
    func be16(_ o: Int) -> UInt16 { UInt16(u8(o)) << 8 | UInt16(u8(o + 1)) }
    func be32(_ o: Int) -> UInt32 { UInt32(be16(o)) << 16 | UInt32(be16(o + 2)) }
    func le16(_ o: Int) -> UInt16 { UInt16(u8(o)) | UInt16(u8(o + 1)) << 8 }
    func le32(_ o: Int) -> UInt32 { UInt32(le16(o)) | UInt32(le16(o + 2)) << 16 }
    func sub(_ o: Int, _ n: Int) -> Data { Data(self[(startIndex + o)..<(startIndex + o + n)]) }

    mutating func appendBE16(_ v: UInt16) { append(UInt8(v >> 8)); append(UInt8(v & 0xFF)) }
    mutating func appendBE32(_ v: UInt32) { appendBE16(UInt16(v >> 16)); appendBE16(UInt16(v & 0xFFFF)) }
    mutating func appendLE16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func appendLE32(_ v: UInt32) { appendLE16(UInt16(v & 0xFFFF)); appendLE16(UInt16(v >> 16)) }
    mutating func setBE32(_ o: Int, _ v: UInt32) {
        let i = startIndex + o
        self[i] = UInt8(v >> 24); self[i + 1] = UInt8((v >> 16) & 0xFF); self[i + 2] = UInt8((v >> 8) & 0xFF); self[i + 3] = UInt8(v & 0xFF)
    }
    mutating func setBE16(_ o: Int, _ v: UInt16) { let i = startIndex + o; self[i] = UInt8(v >> 8); self[i + 1] = UInt8(v & 0xFF) }
}

public struct ShelfError: LocalizedError, Sendable {
    public let message: String
    public init(_ m: String) { message = m }
    public var errorDescription: String? { message }
}
