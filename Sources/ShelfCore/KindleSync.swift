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
    /// KFX imports are converted to EPUB; DRM-protected (store-bought) books are never touched.
    public var importable: Bool { ["azw3", "azw", "mobi", "pdf", "txt", "epub", "kfx"].contains(ext) && !encrypted }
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
    public let storage: DeviceStorage
    public private(set) var manifest = KindleManifest()
    public var summary = SyncSummary()
    public static let folder = "documents/Shelf"

    public convenience init(volume: URL) { self.init(storage: VolumeStorage(root: volume)) }

    public init(storage: DeviceStorage) {
        self.storage = storage
        if let d = storage.read(storage.manifestPath) {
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
        if let d = try? enc.encode(manifest) { try? storage.write(d, to: storage.manifestPath) }
    }

    // MARK: Scan

    public func scan() -> [DeviceFile] {
        let exts: Set<String> = ["azw3", "azw", "mobi", "pdf", "txt", "kfx", "epub"]
        return storage.listFiles(under: "documents").compactMap { path in
            let name = (path as NSString).lastPathComponent, ext = (name as NSString).pathExtension.lowercased()
            guard exts.contains(ext), name != "My Clippings.txt", !path.hasPrefix("documents/.") else { return nil }
            let url = URL(fileURLWithPath: "/" + path)
            var title = FileNaming.titleFromFilename(url), encrypted = false
            if ["azw3", "azw", "mobi"].contains(ext), let head = storage.readHead(path, bytes: 256 * 1024),
               let f = try? MOBIFile(data: head) {
                encrypted = f.isEncrypted
                title = f.metadata(fallbackTitle: title).title
            } else if ext == "kfx" {
                encrypted = storage.readHead(path, bytes: 8).map { !KFXContainer.isKFX($0) } ?? true
                title = TitleCleaner.clean(title, authors: [])
            }
            return DeviceFile(url: url, relPath: path, ext: ext, title: title, encrypted: encrypted)
        }
    }

    // MARK: Pull (device → library)

    /// Reconciles the manifest with what is on the device and imports Kindle-only books.
    /// Returns newly imported books; `summary.turnedOff` lists books the user deleted on the Kindle.
    public func pull(books: [Book], tombstones: Set<UUID>, files: LibraryFiles, importEnabled: Bool,
                     progress: (String, Double) -> Void) -> [Book] {
        progress("Reading Kindle…", 0)
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id.uuidString, $0) })
        for (id, entry) in manifest.entries {
            if !storage.exists(entry.path) {
                manifest.entries[id] = nil
                if let b = byID[id], b.onKindle { summary.turnedOff.insert(b.id) }
            } else if byID[id] == nil {
                if let uuid = UUID(uuidString: id), tombstones.contains(uuid) {
                    storage.delete(entry.path); summary.removed += 1
                }
                manifest.entries[id] = nil
            }
        }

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
                let b: Book
                if f.ext != "kfx", let local = storage.localURL(f.relPath) {
                    b = try files.importFile(local, move: false, onKindle: true)
                } else {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: dir) }
                    var tmp = dir.appendingPathComponent((f.relPath as NSString).lastPathComponent)
                    try storage.copyOut(f.relPath, to: tmp)
                    if f.ext == "kfx" {
                        let epub = tmp.deletingPathExtension().appendingPathExtension("epub")
                        let r = try KFXConverter.convert(tmp, to: epub)
                        let real = TitleCleaner.clean(r.meta.title, authors: r.meta.authors)
                        // A converted book may already be in the library under its real title.
                        if known.contains(where: { TitleMatch.matches(libraryTitle: $0.meta.title, deviceTitle: real) }) {
                            if let b = known.first(where: { TitleMatch.matches(libraryTitle: $0.meta.title, deviceTitle: real)
                                && manifest.entries[$0.id.uuidString] == nil }) {
                                manifest.entries[b.id.uuidString] = .init(path: f.relPath, origin: .device, syncedAt: Date())
                            }
                            continue
                        }
                        tmp = epub
                    }
                    if let ex = try? MetadataIO.read(tmp, format: BookFormat(url: tmp)!), ex.encrypted { summary.kindleOnly += 1; continue }
                    b = try files.importFile(tmp, move: true, onKindle: true)
                }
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
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id.uuidString, $0) })

        for (id, entry) in manifest.entries where byID[id]?.onKindle == false {
            storage.delete(entry.path)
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
            progress("Sending “\(book.meta.title)”", Double(i) / Double(todo.count))
            do {
                let existed = manifest.entries[book.id.uuidString] != nil
                try send(book, files: files)
                if existed { summary.updated += 1 } else { summary.sent += 1 }
            } catch {
                summary.failures.append("\(book.meta.title): \(error.localizedDescription)")
                if !storage.exists("documents") { summary.failures.append("Kindle disconnected"); break }
            }
        }
        saveManifest()
        summary.onDevice = Set(manifest.entries.keys.compactMap(UUID.init(uuidString:)))
    }

    func send(_ book: Book, files: LibraryFiles) throws {
        let fm = FileManager.default
        let src = files.url(book)
        guard fm.fileExists(atPath: src.path) else { throw ShelfError("File is missing from the library") }
        let cover = book.hasCover ? try? Data(contentsOf: files.coverURL(book.id)) : nil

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
        if let free = storage.freeSpace, free < size + 20_000_000 { throw ShelfError("Kindle is full") }

        let old = manifest.entries[book.id.uuidString]?.path
        let base = FileNaming.sanitize("\(book.meta.title) - \(book.meta.primaryAuthor)", max: 110)
        var dest = "\(Self.folder)/\(base).\(ext)", n = 2
        while dest != old, storage.exists(dest) { dest = "\(Self.folder)/\(base) (\(n)).\(ext)"; n += 1 }
        try storage.copyIn(file, to: dest)
        if let old, old != dest { storage.delete(old) }

        if storage.supportsThumbnails, let asin, let cdeType, let cover, let thumb = ImageUtil.jpeg(cover, maxPixel: 500, quality: 0.8) {
            try? storage.write(thumb, to: "system/thumbnails/thumbnail_\(asin)_\(cdeType)_portrait.jpg")
        }
        manifest.entries[book.id.uuidString] = .init(path: dest, origin: .pushed, syncedAt: book.modifiedAt.addingTimeInterval(0.5))
        saveManifest()
    }
}
