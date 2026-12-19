import Foundation

public struct KindleManifest: Codable, Sendable {
    public enum Origin: String, Codable, Sendable { case pushed, device }
    public struct Entry: Codable, Sendable {
        public var path: String          // relative to the volume root
        public var origin: Origin
        public var syncedAt: Date
    }
    public var entries: [String: Entry] = [:]   // book id → entry
}

public struct DeviceFile: Sendable {
    public let url: URL
    public let relPath: String
    public let ext: String
    public let title: String
    public let encrypted: Bool
    public var importable: Bool { ["azw3", "azw", "mobi", "pdf", "txt", "epub"].contains(ext) && !encrypted }
}

public struct SyncSummary: Sendable {
    public var sent = 0, updated = 0, received = 0, removed = 0, kindleOnly = 0
    public var failures: [String] = []
    public var onDevice: Set<UUID> = []
    public var turnedOff: Set<UUID> = []

    public var text: String {
        var parts: [String] = []
        if sent > 0 { parts.append("Sent \(sent)") }
        if updated > 0 { parts.append("Updated \(updated)") }
        if received > 0 { parts.append("Received \(received)") }
        if removed > 0 { parts.append("Removed \(removed)") }
        if !failures.isEmpty { parts.append("\(failures.count) failed") }
        return parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
    }
}

public final class KindleSync {
    public let volume: URL
    public var documents: URL { volume.appendingPathComponent("documents", isDirectory: true) }
    var manifestURL: URL { volume.appendingPathComponent(".shelf/manifest.json") }
    public private(set) var manifest = KindleManifest()
    public var summary = SyncSummary()
    public static let folder = "Shelf"

    public init(volume: URL) {
        self.volume = volume
        if let d = try? Data(contentsOf: manifestURL) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            manifest = (try? dec.decode(KindleManifest.self, from: d)) ?? KindleManifest()
        }
    }

    public static func isKindle(_ v: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: v.appendingPathComponent("documents").path),
              fm.fileExists(atPath: v.appendingPathComponent("system").path) else { return false }
        if v.lastPathComponent.lowercased().contains("kindle") { return true }
        let version = (try? String(contentsOf: v.appendingPathComponent("system/version.txt"), encoding: .utf8)) ?? ""
        return version.contains("Kindle")
    }

    public func saveManifest() {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? enc.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    func rel(_ url: URL) -> String {
        let r = volume.standardizedFileURL.path, p = url.standardizedFileURL.path
        return p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : p
    }

    func abs(_ rel: String) -> URL { volume.appendingPathComponent(rel) }

    // MARK: Scan

    public func scan() -> [DeviceFile] {
        let fm = FileManager.default
        let exts: Set<String> = ["azw3", "azw", "mobi", "pdf", "txt", "kfx", "epub"]
        guard let e = fm.enumerator(at: documents, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        var out: [DeviceFile] = []
        while let u = e.nextObject() as? URL {
            let name = u.lastPathComponent, ext = u.pathExtension.lowercased()
            if ext == "sdr" || name == "dictionaries" { e.skipDescendants(); continue }
            guard exts.contains(ext), name != "My Clippings.txt" else { continue }
            var title = FileNaming.titleFromFilename(u), encrypted = false
            if ["azw3", "azw", "mobi"].contains(ext), let f = try? MOBIFile(url: u) {
                encrypted = f.isEncrypted
                title = f.metadata(fallbackTitle: title).title
            }
            out.append(DeviceFile(url: u, relPath: rel(u), ext: ext, title: title, encrypted: encrypted))
        }
        return out
    }

    // MARK: Pull (device → library)

    /// Reconciles the manifest with what is on the device and imports Kindle-only books.
    /// Returns newly imported books; `summary.turnedOff` lists books the user deleted on the Kindle.
    public func pull(books: [Book], tombstones: Set<UUID>, files: LibraryFiles, importEnabled: Bool,
                     progress: (String, Double) -> Void) -> [Book] {
        let fm = FileManager.default
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id.uuidString, $0) })
        for (id, entry) in manifest.entries {
            if !fm.fileExists(atPath: abs(entry.path).path) {
                manifest.entries[id] = nil
                if let b = byID[id], b.onKindle { summary.turnedOff.insert(b.id) }
            } else if byID[id] == nil {
                if let uuid = UUID(uuidString: id), tombstones.contains(uuid) {
                    try? fm.removeItem(at: abs(entry.path)); summary.removed += 1
                }
                manifest.entries[id] = nil
            }
        }

        progress("Reading Kindle…", 0)
        let managed = Set(manifest.entries.values.map(\.path))
        var known = books
        var imported: [Book] = []
        let unmanaged = scan().filter { !managed.contains($0.relPath) }
        for (i, f) in unmanaged.enumerated() {
            let matches = known.filter { TitleMatch.matches(libraryTitle: $0.meta.title, deviceTitle: f.title) }
            if let b = matches.first(where: { manifest.entries[$0.id.uuidString] == nil }) {
                manifest.entries[b.id.uuidString] = .init(path: f.relPath, origin: .device, syncedAt: Date())
                continue
            }
            guard matches.isEmpty, importEnabled, f.importable else {
                if matches.isEmpty { summary.kindleOnly += 1 }
                continue
            }
            progress("Copying “\(f.title)” to Mac", Double(i) / Double(max(unmanaged.count, 1)))
            do {
                let b = try files.importFile(f.url, move: false, onKindle: true)
                imported.append(b); known.append(b)
                manifest.entries[b.id.uuidString] = .init(path: f.relPath, origin: .device, syncedAt: Date())
                summary.received += 1
            } catch {
                summary.failures.append("\(f.title): \(error.localizedDescription)")
            }
        }
        saveManifest()
        return imported
    }

    // MARK: Push (library → device)

    public func push(books: [Book], files: LibraryFiles, progress: (String, Double) -> Void) {
        let fm = FileManager.default
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id.uuidString, $0) })

        for (id, entry) in manifest.entries where byID[id]?.onKindle == false {
            try? fm.removeItem(at: abs(entry.path))
            manifest.entries[id] = nil
            summary.removed += 1
        }
        saveManifest()

        let todo = books.filter { b in
            guard b.onKindle, !summary.turnedOff.contains(b.id) else { return false }
            guard let e = manifest.entries[b.id.uuidString] else { return true }
            return e.origin == .pushed && b.modifiedAt.timeIntervalSince(e.syncedAt) > 1
        }
        for (i, book) in todo.enumerated() {
            guard fm.fileExists(atPath: documents.path) else { summary.failures.append("Kindle disconnected"); break }
            progress("Sending “\(book.meta.title)”", Double(i) / Double(todo.count))
            do {
                let existed = manifest.entries[book.id.uuidString] != nil
                try send(book, files: files)
                if existed { summary.updated += 1 } else { summary.sent += 1 }
            } catch {
                summary.failures.append("\(book.meta.title): \(error.localizedDescription)")
            }
        }
        saveManifest()
        summary.onDevice = Set(manifest.entries.keys.compactMap(UUID.init(uuidString:)))
    }

    func send(_ book: Book, files: LibraryFiles) throws {
        let fm = FileManager.default
        let src = files.url(book)
        guard fm.fileExists(atPath: src.path) else { throw ShelfError("File is missing from the library") }
        let coverURL = files.coverURL(book.id)
        let cover = book.hasCover ? try? Data(contentsOf: coverURL) : nil

        var file = src, ext = book.format.rawValue
        var asin: String?, cdeType: String?
        if book.format == .epub {
            let stamp = Int(book.modifiedAt.timeIntervalSince1970)
            let cached = files.cacheDir.appendingPathComponent("\(book.id.uuidString)-\(stamp).mobi")
            if !fm.fileExists(atPath: cached.path) {
                for old in (try? fm.contentsOfDirectory(at: files.cacheDir, includingPropertiesForKeys: nil)) ?? []
                where old.lastPathComponent.hasPrefix(book.id.uuidString) { try? fm.removeItem(at: old) }
                try MOBIWriter.convert(epub: src, meta: book.meta, cover: cover, asin: book.kindleKey, to: cached)
            }
            file = cached; ext = "mobi"; asin = book.kindleKey; cdeType = "EBOK"
        } else if book.format.isMobiFamily, let m = try? MOBIFile(url: src) {
            asin = m.asin; cdeType = m.cdeType
        }

        let size = (try? fm.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
        if let free = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(free) < size + 20_000_000 { throw ShelfError("Kindle is full") }

        let old = manifest.entries[book.id.uuidString].map { abs($0.path) }
        let dir = documents.appendingPathComponent(Self.folder, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = FileNaming.sanitize("\(book.meta.title) - \(book.meta.primaryAuthor)", max: 110)
        let dest = FileNaming.unique(dir, base: base, ext: ext, ignoring: old)
        let tmp = dir.appendingPathComponent(".\(UUID().uuidString).part")
        try fm.copyItem(at: file, to: tmp)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: tmp, to: dest)
        if let old, old.standardizedFileURL != dest.standardizedFileURL { try? fm.removeItem(at: old) }

        if let asin, let cdeType, let cover, let thumb = ImageUtil.jpeg(cover, maxPixel: 500, quality: 0.8) {
            let tdir = volume.appendingPathComponent("system/thumbnails", isDirectory: true)
            if fm.fileExists(atPath: tdir.path) {
                try? thumb.write(to: tdir.appendingPathComponent("thumbnail_\(asin)_\(cdeType)_portrait.jpg"))
            }
        }
        manifest.entries[book.id.uuidString] = .init(path: rel(dest), origin: .pushed, syncedAt: book.modifiedAt.addingTimeInterval(0.5))
        saveManifest()
    }
}
