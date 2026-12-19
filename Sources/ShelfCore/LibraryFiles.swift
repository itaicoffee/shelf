import Foundation

/// File-system side of the library: `<root>/<Author>/<Title>.<ext>` plus `<root>/.shelf/` for the database and covers.
/// Thread-safe in the sense that it holds no mutable state; callers serialize mutations.
public struct LibraryFiles: Sendable {
    public let root: URL
    public var shelfDir: URL { root.appendingPathComponent(".shelf", isDirectory: true) }
    public var coversDir: URL { shelfDir.appendingPathComponent("covers", isDirectory: true) }
    public var dbURL: URL { shelfDir.appendingPathComponent("library.json") }
    public var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Shelf/kindle", isDirectory: true)
    }

    public init(root: URL) {
        self.root = root
        let fm = FileManager.default
        for d in [root, shelfDir, coversDir, cacheDir] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    public func url(_ book: Book) -> URL { root.appendingPathComponent(book.path) }
    public func coverURL(_ id: UUID) -> URL { coversDir.appendingPathComponent(id.uuidString + ".jpg") }

    // MARK: DB

    public func loadDB() -> LibraryDB {
        guard let d = try? Data(contentsOf: dbURL) else { return LibraryDB() }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(LibraryDB.self, from: d)) ?? LibraryDB()
    }

    public func saveDB(_ db: LibraryDB) throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(db).write(to: dbURL, options: .atomic)
    }

    // MARK: Import

    public static let extensions = Set(BookFormat.allCases.map(\.rawValue))

    public static func isBook(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased()) && !url.lastPathComponent.hasPrefix(".")
    }

    /// Recursively lists book files (skipping hidden folders and Kindle sidecar `.sdr` folders).
    public static func bookFiles(in dir: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) else { return [] }
        if !isDir.boolValue { return isBook(dir) ? [dir] : [] }
        let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        var out: [URL] = []
        while let u = e?.nextObject() as? URL {
            if u.pathExtension.lowercased() == "sdr" { e?.skipDescendants(); continue }
            if isBook(u) { out.append(u.standardizedFileURL) }
        }
        return out
    }

    /// Reads metadata, then copies (or moves) the file into place. Returns the new book.
    public func importFile(_ src: URL, move: Bool, onKindle: Bool, extracted: ExtractedBook? = nil) throws -> Book {
        guard let format = BookFormat(url: src) else { throw ShelfError("Unsupported file type") }
        let ex = try extracted ?? MetadataIO.read(src, format: format)
        let id = UUID()
        let dest = destination(for: ex.meta, ext: src.pathExtension.lowercased(), current: move ? src : nil)
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if dest.standardizedFileURL != src.standardizedFileURL {
            if move { try fm.moveItem(at: src, to: dest); removeEmptyParents(of: src) }
            else { try fm.copyItem(at: src, to: dest) }
        }
        var hasCover = false
        if let c = ex.cover, let jpg = ImageUtil.jpeg(c, maxPixel: 1200) {
            hasCover = (try? jpg.write(to: coverURL(id))) != nil
        }
        let size = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0
        return Book(id: id, meta: ex.meta, format: format, path: relative(dest), fileSize: size, hasCover: hasCover, onKindle: onKindle)
    }

    public func destination(for meta: BookMetadata, ext: String, current: URL?) -> URL {
        let dir = root.appendingPathComponent(FileNaming.sanitize(meta.primaryAuthor, max: 60), isDirectory: true)
        return FileNaming.unique(dir, base: FileNaming.sanitize(meta.title, max: 90), ext: ext, ignoring: current)
    }

    public func relative(_ url: URL) -> String {
        let r = root.standardizedFileURL.path, p = url.standardizedFileURL.path
        return p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : p
    }

    /// Writes metadata into the file and renames it to match. Returns the updated book.
    public func applyMetadata(_ book: Book, meta: BookMetadata, newCover: Data?) throws -> Book {
        var b = book
        let src = url(book)
        do { try MetadataIO.write(meta, cover: newCover, to: src, format: book.format) }
        catch { NSLog("Shelf: could not embed metadata in \(src.lastPathComponent): \(error)") }
        let dest = destination(for: meta, ext: src.pathExtension.lowercased(), current: src)
        if dest.standardizedFileURL != src.standardizedFileURL {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: src, to: dest)
            removeEmptyParents(of: src)
            b.path = relative(dest)
        }
        if let newCover, let jpg = ImageUtil.jpeg(newCover, maxPixel: 1200) {
            try jpg.write(to: coverURL(book.id), options: .atomic)
            b.hasCover = true
            b.coverVersion += 1
        }
        b.meta = meta
        b.modifiedAt = Date()
        b.fileSize = (try? FileManager.default.attributesOfItem(atPath: url(b).path)[.size] as? Int64) ?? b.fileSize
        return b
    }

    public func trash(_ book: Book) {
        let u = url(book)
        try? FileManager.default.trashItem(at: u, resultingItemURL: nil)
        try? FileManager.default.removeItem(at: coverURL(book.id))
        removeEmptyParents(of: u)
    }

    func removeEmptyParents(of url: URL) {
        var dir = url.deletingLastPathComponent().standardizedFileURL
        let fm = FileManager.default
        while dir.path.hasPrefix(root.standardizedFileURL.path + "/") {
            let items = (try? fm.contentsOfDirectory(atPath: dir.path))?.filter { $0 != ".DS_Store" } ?? ["x"]
            guard items.isEmpty else { break }
            try? fm.removeItem(at: dir)
            dir = dir.deletingLastPathComponent()
        }
    }
}
